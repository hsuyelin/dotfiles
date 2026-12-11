#!/usr/bin/env python3
"""Rebuild pinned upstream plugins without resetting the dotfiles worktree."""
import argparse
import contextlib
import copy
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.parse
import urllib.request
import zipfile


class UpdateError(Exception):
    pass


def digest(data):
    return hashlib.sha256(data).hexdigest()


def relative(value):
    path = PurePosixPath(value)
    if path.is_absolute() or '..' in path.parts or not path.parts:
        raise UpdateError(f'Unsafe relative path: {value}')
    return Path(*path.parts)


def safe_target(root, name):
    path = root / relative(name)
    for parent in (path, *path.parents):
        if parent == root:
            break
        if parent.is_symlink():
            raise UpdateError(f'Refusing symlink: {parent}')
    return path


def inventory(path):
    if not path.exists():
        return {}
    files = [path] if path.is_file() else sorted(path.rglob('*'))
    result = {}
    for file in files:
        if file.is_symlink():
            raise UpdateError(f'Refusing symlink: {file}')
        if file.is_file():
            name = '.' if path.is_file() else file.relative_to(path).as_posix()
            result[name] = {'sha256': digest(file.read_bytes()),
                            'executable': bool(file.stat().st_mode & 0o111)}
    return result


def destinations(component):
    return [mapping['destination'] for archive in component['archives']
            for mapping in archive['mappings']]


def validate_manifest(manifest):
    if manifest.get('schema') != 1:
        raise UpdateError('Unsupported upstream lock schema')
    owned = []
    for name, component in manifest['components'].items():
        if not re.fullmatch(r'[\w.-]+/[\w.-]+', component['repo']):
            raise UpdateError(f'Invalid repository for {name}')
        for dest in destinations(component):
            path = relative(dest)
            if path.parts[0] not in ('scripts', 'fonts', 'licenses') or len(path.parts) < 2:
                raise UpdateError(f'Unmanaged destination: {dest}')
            for previous in owned:
                if path == previous or path in previous.parents or previous in path.parents:
                    raise UpdateError(f'Overlapping destination: {dest}')
            owned.append(path)
        if set(component['installed']) != set(destinations(component)):
            raise UpdateError(f'Incomplete installed inventory: {name}')


def check_component(root, component):
    for dest, expected in component['installed'].items():
        if inventory(safe_target(root, dest)) != expected:
            raise UpdateError(f'Local drift in {dest}; preserve your edits before updating')
    for patch in component.get('patches', []):
        data = safe_target(root, patch['path']).read_bytes()
        if digest(data) != patch['sha256']:
            raise UpdateError(f'Patch changed: {patch["path"]}; review and refresh its lock digest')
        in_hunk = False
        for line in data.decode().splitlines():
            if line.startswith('diff --git '):
                in_hunk = False
            elif line.startswith('@@ '):
                in_hunk = True
            if not in_hunk and line.startswith(('--- ', '+++ ')):
                name = line[4:].split('\t', 1)[0]
                if name == '/dev/null':
                    continue
                if name.startswith('"'):
                    raise UpdateError('Quoted patch paths are unsupported; use unquoted UTF-8 paths')
                path = relative(name[2:])
                owned = [relative(dest) for dest in destinations(component)]
                if not any(path == dest or dest in path.parents for dest in owned):
                    raise UpdateError(f'Patch escapes component ownership: {path}')


def fetch(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != 'https' or parsed.hostname not in ('github.com', 'codeload.github.com', 'api.github.com'):
        raise UpdateError(f'Unapproved upstream URL: {url}')
    request = urllib.request.Request(url, headers={'User-Agent': 'mpv-dotfiles-updater', 'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read()


def archive_data(archive, cache):
    sha = archive['sha256']
    if not re.fullmatch('[0-9a-f]{64}', sha):
        raise UpdateError('Invalid archive SHA-256')
    cache.mkdir(parents=True, exist_ok=True)
    path = cache / sha
    data = path.read_bytes() if path.exists() else fetch(archive['url'])
    if digest(data) != sha:
        raise UpdateError(f'Archive checksum mismatch: {archive["url"]}')
    if not path.exists():
        fd, temp = tempfile.mkstemp(dir=cache)
        try:
            with os.fdopen(fd, 'wb') as stream:
                stream.write(data)
            os.replace(temp, path)
        finally:
            Path(temp).unlink(missing_ok=True)
    return data


def extract(archive, data, target):
    strip = archive.get('strip_components', 0)

    def output(name, mode, content):
        source = PurePosixPath(name)
        if source.is_absolute() or '..' in source.parts:
            raise UpdateError(f'Unsafe archive path: {name}')
        parts = source.parts[strip:]
        if not parts:
            return
        dest = target.joinpath(*parts)
        if dest.exists():
            raise UpdateError(f'Duplicate archive file: {name}')
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(content)
        dest.chmod(0o755 if mode & 0o111 else 0o644)

    if archive['format'] == 'tar.gz':
        with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as bundle:
            for member in bundle:
                if member.isdir():
                    continue
                if not member.isfile():
                    raise UpdateError(f'Unsupported archive entry: {member.name}')
                output(member.name, member.mode, bundle.extractfile(member).read())
    elif archive['format'] == 'zip':
        with zipfile.ZipFile(io.BytesIO(data)) as bundle:
            for member in bundle.infolist():
                if member.is_dir():
                    continue
                mode = member.external_attr >> 16
                if stat.S_ISLNK(mode):
                    raise UpdateError(f'Archive symlink: {member.filename}')
                output(member.filename, mode, bundle.read(member))
    else:
        raise UpdateError(f'Unsupported archive format: {archive["format"]}')


def build(root, component, stage, cache):
    for archive in component['archives']:
        with tempfile.TemporaryDirectory(prefix='source-', dir=stage.parent) as temp:
            source_root = Path(temp)
            extract(archive, archive_data(archive, cache), source_root)
            for mapping in archive['mappings']:
                src = source_root if mapping['source'] == '.' else source_root / relative(mapping['source'])
                dest = stage / relative(mapping['destination'])
                dest.parent.mkdir(parents=True, exist_ok=True)
                if src.is_dir():
                    shutil.copytree(src, dest)
                elif src.is_file():
                    shutil.copy2(src, dest)
                else:
                    raise UpdateError(f'Upstream payload missing: {mapping["source"]}')
    # Never let git apply discover the containing dotfiles checkout.
    subprocess.run(['git', 'init', '-q', str(stage)], check=True, capture_output=True)
    try:
        for patch in component.get('patches', []):
            data = safe_target(root, patch['path']).read_bytes()
            if digest(data) != patch['sha256']:
                raise UpdateError(f'Patch checksum mismatch: {patch["path"]}')
            command = ['git', '-c', 'core.safecrlf=false', 'apply', '--whitespace=nowarn']
            for flags in (['--check'], []):
                result = subprocess.run(command + flags + ['-'], input=data, cwd=stage, capture_output=True)
                if result.returncode:
                    raise UpdateError(f'Patch conflict: {patch["path"]}\n{result.stderr.decode(errors="replace")}')
    finally:
        shutil.rmtree(stage / '.git')
    owned = destinations(component)
    for file in stage.rglob('*'):
        if file.is_file() and not any(file == stage / dest or stage / dest in file.parents for dest in owned):
            raise UpdateError(f'Patch writes outside component ownership: {file.relative_to(stage)}')
    # Syntax checks happen only after every patch has been applied.
    if shutil.which('luac'):
        for file in stage.rglob('*.lua'):
            result = subprocess.run(['luac', '-p', str(file)], capture_output=True, text=True)
            if result.returncode:
                raise UpdateError(f'Lua syntax: {file}\n{result.stderr}')
    return {dest: inventory(stage / dest) for dest in owned}


def remove(path):
    if path.is_dir():
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def recover(root):
    transaction = root / '_cache/upstream-transaction'
    journal = transaction / 'journal.json'
    if not journal.exists():
        return
    if (transaction / 'committed').exists():
        shutil.rmtree(transaction)
        return
    entries = json.loads(journal.read_text())
    for entry in reversed(entries):
        dest = safe_target(root, entry['destination'])
        backup = transaction / relative(entry['backup'])
        if backup.exists():
            remove(dest)
            dest.parent.mkdir(parents=True, exist_ok=True)
            os.replace(backup, dest)
        elif not entry['existed']:
            remove(dest)
    shutil.rmtree(transaction)
    print('Recovered interrupted upstream installation', file=sys.stderr)


def install(root, replacements):
    transaction = root / '_cache/upstream-transaction'
    transaction.mkdir(parents=True)
    entries = []
    for index, (name, source) in enumerate(replacements):
        dest = safe_target(root, name)
        entries.append({'destination': name, 'backup': str(index), 'existed': dest.exists()})
    with (transaction / 'journal.json').open('w') as stream:
        json.dump(entries, stream)
        stream.flush()
        os.fsync(stream.fileno())
    try:
        for entry, (_, source) in zip(entries, replacements):
            dest = safe_target(root, entry['destination'])
            dest.parent.mkdir(parents=True, exist_ok=True)
            if entry['existed']:
                os.replace(dest, transaction / entry['backup'])
            os.replace(source, dest)
        (transaction / 'committed').touch()
    except BaseException:
        recover(root)
        raise
    shutil.rmtree(transaction)


def remote_revision(repo, ref):
    if re.fullmatch(r'[0-9a-f]{40}', ref):
        return ref
    refs = ['HEAD'] if ref == 'HEAD' else [f'refs/tags/{ref}', f'refs/tags/{ref}^{{}}', f'refs/heads/{ref}']
    result = subprocess.run(['git', 'ls-remote', f'https://github.com/{repo}.git', *refs],
                            capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise UpdateError(f'Cannot resolve {repo}@{ref}: {result.stderr.strip()}')
    matches = dict(line.split()[::-1] for line in result.stdout.splitlines())
    for candidate in ([f'refs/tags/{ref}^{{}}', f'refs/tags/{ref}', f'refs/heads/{ref}'] if ref != 'HEAD' else ['HEAD']):
        if candidate in matches:
            return matches[candidate]
    raise UpdateError(f'Unknown upstream ref: {repo}@{ref}')


def latest_release(repo):
    request = urllib.request.Request(f'https://github.com/{repo}/releases/latest',
                                     headers={'User-Agent': 'mpv-dotfiles-updater'})
    with urllib.request.urlopen(request, timeout=30) as response:
        url = response.url
    marker = f'https://github.com/{repo}/releases/tag/'
    if not url.startswith(marker):
        raise UpdateError(f'No stable release for {repo}; use an explicit tag or commit')
    return urllib.parse.unquote(url[len(marker):])


def resolve(component, ref):
    updated = copy.deepcopy(component)
    repo = component['repo']
    revision = remote_revision(repo, ref)
    updated.update(ref=ref, revision=revision)
    for archive in updated['archives']:
        if archive['kind'] == 'source':
            archive['url'] = f'https://codeload.github.com/{repo}/tar.gz/{revision}'
        elif archive['kind'] == 'release':
            archive['url'] = (f'https://github.com/{repo}/releases/download/'
                              f'{urllib.parse.quote(ref, safe="")}/{urllib.parse.quote(archive["asset"], safe="")}')
        else:
            raise UpdateError('Unknown archive update kind')
        archive['sha256'] = digest(fetch(archive['url']))
    return updated


def run(args):
    root = args.root.resolve()
    lock = root / 'upstream.lock.json'
    with contextlib.ExitStack() as stack:
        mutex = stack.enter_context((root / '.upstream-update.lock').open('a'))
        try:
            fcntl.flock(mutex, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise UpdateError('Another upstream update is running') from exc
        if (root / '_cache/upstream-transaction/journal.json').exists():
            if args.command in ('check', 'outdated') or args.dry_run:
                raise UpdateError('Interrupted installation; run sync to recover it')
            recover(root)
        manifest = json.loads(lock.read_text())
        original = copy.deepcopy(manifest)
        validate_manifest(manifest)
        names = list(dict.fromkeys(args.components or list(manifest['components'])))
        if set(names) - manifest['components'].keys():
            raise UpdateError('Unknown component: ' + ', '.join(set(names) - manifest['components'].keys()))
        if args.command == 'update' and (len(names) != 1 or not args.ref):
            raise UpdateError('update requires one component and --ref TAG_OR_COMMIT')
        for name in names:
            component = manifest['components'][name]
            check_component(root, component)
            if args.command == 'outdated':
                if not any(archive['kind'] == 'release' for archive in component['archives']):
                    head = remote_revision(component['repo'], 'HEAD')
                    print(f'{name}: pinned {component["revision"][:12]}; upstream HEAD {head[:12]}')
                    continue
                release = latest_release(component['repo'])
                print(f'{name}: pinned {component["ref"]}; latest stable {release}')
            else:
                print(f'{name}: {component["ref"]} ({len(component["patches"])} patches), installed files clean')
        if args.command in ('check', 'outdated'):
            return
        cache = root / '_cache/upstream'
        with tempfile.TemporaryDirectory(prefix='.upstream-stage-', dir=root) as temp:
            temp = Path(temp)
            replacements = []
            for name in names:
                old = manifest['components'][name]
                component = resolve(old, args.ref) if args.command == 'update' else old
                stage = temp / name
                stage.mkdir()
                installed = build(root, component, stage, cache)
                if args.command == 'sync' and installed != old['installed']:
                    raise UpdateError(f'Reconstruction differs from lock for {name}')
                component['installed'] = installed
                manifest['components'][name] = component
                replacements.extend((dest, stage / dest) for dest in destinations(component))
            validate_manifest(manifest)
            # Recheck after network and patch work; never overwrite edits made meanwhile.
            if original != json.loads(lock.read_text()):
                raise UpdateError('Upstream lock changed during update')
            for name in names:
                check_component(root, original['components'][name])
            if args.dry_run:
                print('Dry run passed: sources verified and patches replayed; installation unchanged')
                return
            new_lock = temp / 'upstream.lock.json'
            new_lock.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + '\n')
            replacements.append(('upstream.lock.json', new_lock))
            install(root, replacements)
            print('Installed successfully. Restart mpv; configs and playback state were not modified.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['check', 'sync', 'update', 'outdated'])
    parser.add_argument('components', nargs='*', help='Default: every locked component')
    parser.add_argument('--ref', help='Explicit upstream tag/commit for update (one component only)')
    parser.add_argument('--dry-run', action='store_true', help='Rebuild/validate without installing')
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parent)
    args = parser.parse_args()
    try:
        run(args)
    except (UpdateError, OSError, ValueError, KeyError, subprocess.SubprocessError, tarfile.TarError, zipfile.BadZipFile) as exc:
        parser.exit(1, f'Error: {exc}\n')


if __name__ == '__main__':
    main()
