import argparse
import copy
import importlib.util
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('updater', Path(__file__).resolve().parents[1] / 'update-upstream.py')
updater = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(updater)


class UpstreamTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'scripts/component').mkdir(parents=True)
        (self.root / 'scripts/component/main.lua').write_text('return "local"\n')
        (self.root / 'script-opts').mkdir()
        (self.root / 'script-opts/component.conf').write_text('preference=yes\n')
        (self.root / 'files').mkdir()
        (self.root / 'files/history').write_text('keep me\n')
        (self.root / 'patches').mkdir()
        self.patch = self.root / 'patches/component.patch'
        self.patch.write_text('--- a/scripts/component/main.lua\n+++ b/scripts/component/main.lua\n@@ -1 +1 @@\n-return "upstream"\n+return "local"\n')
        data = self.archive('return "upstream"\n')
        sha = updater.digest(data)
        self.cache = self.root / '_cache/upstream'
        self.cache.mkdir(parents=True)
        (self.cache / sha).write_bytes(data)
        self.component = {
            'repo': 'example/component', 'ref': 'v1', 'revision': 'a' * 40,
            'archives': [{'kind': 'source', 'url': 'https://codeload.github.com/example/component/tar.gz/' + 'a' * 40,
                          'sha256': sha, 'format': 'tar.gz', 'strip_components': 1,
                          'mappings': [{'source': 'src', 'destination': 'scripts/component'}]}],
            'patches': [{'path': 'patches/component.patch', 'sha256': updater.digest(self.patch.read_bytes())}],
            'installed': {'scripts/component': updater.inventory(self.root / 'scripts/component')},
        }
        self.lock = {'schema': 1, 'components': {'component': self.component}}
        self.save_lock()

    @staticmethod
    def archive(text, name='package/src/main.lua'):
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode='w:gz') as bundle:
            item = tarfile.TarInfo(name)
            content = text.encode()
            item.size = len(content)
            bundle.addfile(item, io.BytesIO(content))
        return stream.getvalue()

    def save_lock(self):
        (self.root / 'upstream.lock.json').write_text(json.dumps(self.lock))

    def args(self, command='sync', dry_run=False):
        return argparse.Namespace(root=self.root, command=command, components=['component'], ref=None, dry_run=dry_run)

    def snapshot(self):
        return {p.relative_to(self.root).as_posix(): p.read_bytes() for p in self.root.rglob('*')
                if p.is_file() and '_cache' not in p.parts and p.name != '.upstream-update.lock'}

    def test_sync_replays_patch_idempotently_preserving_local_state(self):
        with patch.object(updater, 'fetch', side_effect=AssertionError('Unexpected network')):
            updater.run(self.args())
            after_first = self.snapshot()
            updater.run(self.args())
        self.assertEqual(self.snapshot(), after_first)
        self.assertEqual((self.root / 'scripts/component/main.lua').read_text(), 'return "local"\n')
        self.assertEqual((self.root / 'files/history').read_text(), 'keep me\n')
        self.assertEqual((self.root / 'script-opts/component.conf').read_text(), 'preference=yes\n')

    def test_dry_run_does_not_install(self):
        before = self.snapshot()
        updater.run(self.args(dry_run=True))
        self.assertEqual(self.snapshot(), before)

    def test_local_drift_refused_without_losing_edits(self):
        target = self.root / 'scripts/component/main.lua'
        target.write_text('return "uncommitted"\n')
        before = self.snapshot()
        with self.assertRaisesRegex(updater.UpdateError, 'Local drift'):
            updater.run(self.args())
        self.assertEqual(self.snapshot(), before)

    def test_checksum_failure_keeps_installation(self):
        (self.cache / self.component['archives'][0]['sha256']).write_bytes(b'corrupt')
        before = self.snapshot()
        with self.assertRaisesRegex(updater.UpdateError, 'checksum mismatch'):
            updater.run(self.args())
        self.assertEqual(self.snapshot(), before)

    def test_patch_conflict_keeps_installation(self):
        self.patch.write_text(self.patch.read_text().replace('-return "upstream"', '-return "other"'))
        self.component['patches'][0]['sha256'] = updater.digest(self.patch.read_bytes())
        self.save_lock()
        before = self.snapshot()
        with self.assertRaisesRegex(updater.UpdateError, 'Patch conflict'):
            updater.run(self.args())
        self.assertEqual(self.snapshot(), before)

    def test_update_installs_explicit_new_ref_and_lock_together(self):
        candidate = copy.deepcopy(self.component)
        candidate.update(ref='v2', revision='b' * 40)
        candidate['patches'] = []
        data = self.archive('return "new upstream"\n')
        sha = updater.digest(data)
        candidate['archives'][0]['sha256'] = sha
        (self.cache / sha).write_bytes(data)
        args = self.args('update')
        args.ref = 'v2'
        with patch.object(updater, 'resolve', return_value=candidate):
            updater.run(args)
        self.assertEqual((self.root / 'scripts/component/main.lua').read_text(), 'return "new upstream"\n')
        lock = json.loads((self.root / 'upstream.lock.json').read_text())
        self.assertEqual(lock['components']['component']['ref'], 'v2')
        updater.check_component(self.root, lock['components']['component'])

    def test_install_failure_restores_previous_files_and_lock(self):
        stage = self.root / 'stage'
        stage.mkdir()
        source = stage / 'new.lua'
        source.write_text('new\n')
        before = self.snapshot()
        real_replace = updater.os.replace

        def fail_source(src, dst):
            if Path(src) == source:
                raise OSError('Simulated install failure')
            return real_replace(src, dst)

        with patch.object(updater.os, 'replace', side_effect=fail_source):
            with self.assertRaisesRegex(OSError, 'Simulated'):
                updater.install(self.root, [('scripts/component/main.lua', source)])
        self.assertEqual(self.snapshot(), before)

    def test_interrupted_installation_rolls_back(self):
        target = self.root / 'scripts/component/main.lua'
        transaction = self.root / '_cache/upstream-transaction'
        transaction.mkdir()
        target.rename(transaction / '0')
        target.write_text('partial install\n')
        (transaction / 'journal.json').write_text(json.dumps([
            {'destination': 'scripts/component/main.lua', 'backup': '0', 'existed': True}]))
        updater.recover(self.root)
        self.assertEqual(target.read_text(), 'return "local"\n')
        self.assertFalse(transaction.exists())

    def test_committed_transaction_cleanup_does_not_rollback(self):
        transaction = self.root / '_cache/upstream-transaction'
        transaction.mkdir()
        (transaction / 'journal.json').write_text('[]')
        (transaction / 'committed').touch()
        updater.recover(self.root)
        self.assertEqual((self.root / 'scripts/component/main.lua').read_text(), 'return "local"\n')
        self.assertFalse(transaction.exists())

    def test_archive_path_traversal_refused(self):
        with self.assertRaisesRegex(updater.UpdateError, 'Unsafe archive'):
            updater.extract({'format': 'tar.gz'}, self.archive('bad', '../escape'), self.root / 'stage')
        self.assertFalse((self.root.parent / 'escape').exists())

    def test_symlink_destination_refused(self):
        (self.root / 'scripts/alias').symlink_to(self.root / 'files', target_is_directory=True)
        with self.assertRaisesRegex(updater.UpdateError, 'symlink'):
            updater.safe_target(self.root, 'scripts/alias/history')

    def test_patch_cannot_modify_user_configuration(self):
        self.patch.write_text('--- a/script-opts/component.conf\n+++ b/script-opts/component.conf\n@@ -1 +1 @@\n-preference=yes\n+preference=no\n')
        self.component['patches'][0]['sha256'] = updater.digest(self.patch.read_bytes())
        with self.assertRaisesRegex(updater.UpdateError, 'ownership'):
            updater.check_component(self.root, self.component)
        self.assertEqual((self.root / 'script-opts/component.conf').read_text(), 'preference=yes\n')

    def test_missing_upstream_mapping_does_not_install(self):
        self.component['archives'][0]['mappings'][0]['source'] = 'removed'
        self.save_lock()
        before = self.snapshot()
        with self.assertRaisesRegex(updater.UpdateError, 'payload missing'):
            updater.run(self.args())
        self.assertEqual(self.snapshot(), before)

    def test_second_update_refused_while_locked(self):
        import fcntl
        with (self.root / '.upstream-update.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(updater.UpdateError, 'Another upstream update'):
                updater.run(self.args())

    def test_network_failure_keeps_installation(self):
        (self.cache / self.component['archives'][0]['sha256']).unlink()
        before = self.snapshot()
        with patch.object(updater, 'fetch', side_effect=OSError('Network unavailable')):
            with self.assertRaisesRegex(OSError, 'Network unavailable'):
                updater.run(self.args())
        self.assertEqual(self.snapshot(), before)

    def test_missing_owned_file_detected(self):
        (self.root / 'scripts/component/main.lua').unlink()
        with self.assertRaisesRegex(updater.UpdateError, 'Local drift'):
            updater.check_component(self.root, self.component)

    def test_annotated_tag_resolves_peeled_commit(self):
        result = argparse.Namespace(returncode=0, stdout=(
            '1' * 40 + '\trefs/tags/v2\n' + '2' * 40 + '\trefs/tags/v2^{}\n'), stderr='')
        with patch.object(updater.subprocess, 'run', return_value=result):
            self.assertEqual(updater.remote_revision('example/component', 'v2'), '2' * 40)

    def test_unknown_upstream_ref_does_not_change_installation(self):
        before = self.snapshot()
        result = argparse.Namespace(returncode=0, stdout='', stderr='')
        with patch.object(updater.subprocess, 'run', return_value=result):
            with self.assertRaisesRegex(updater.UpdateError, 'Unknown upstream ref'):
                updater.resolve(self.component, 'missing')
        self.assertEqual(self.snapshot(), before)

    def test_release_resolution_downloads_without_rest_api(self):
        candidate = copy.deepcopy(self.component)
        candidate['archives'][0].update(kind='release', asset='plugin.zip', format='zip', strip_components=0)
        with patch.object(updater, 'remote_revision', return_value='b' * 40):
            with patch.object(updater, 'fetch', return_value=b'release archive') as fetch:
                resolved = updater.resolve(candidate, 'v2')
        fetch.assert_called_once_with('https://github.com/example/component/releases/download/v2/plugin.zip')
        self.assertEqual(resolved['archives'][0]['sha256'], updater.digest(b'release archive'))
        self.assertEqual(resolved['revision'], 'b' * 40)

    def test_overlapping_component_ownership_refused(self):
        self.lock['components']['other'] = copy.deepcopy(self.component)
        with self.assertRaisesRegex(updater.UpdateError, 'Overlapping'):
            updater.validate_manifest(self.lock)


if __name__ == '__main__':
    unittest.main()
