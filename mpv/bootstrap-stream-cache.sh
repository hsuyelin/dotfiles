#!/bin/sh
# Install the matching upstream Stream Cache daemon, not its Lua/config files.
set -eu

case "$(uname -s):$(uname -m)" in
    Darwin:arm64)
        asset=mpv-stream-cache-macos-arm64.tar.gz
        checksum=9fada66a2e56e8ee9ff9d4ed5a7dbc5bbecabe754e5d8b99169d37fda7093614
        ;;
    Darwin:x86_64)
        asset=mpv-stream-cache-macos-x86_64.tar.gz
        checksum=b534946ab9ee79bee7c1525c27309078eb9520c90094fd5e92a26270d44793d3f
        ;;
    *) printf '%s\n' 'The bundled Stream Cache setup supports macOS only.' >&2; exit 1 ;;
esac

config_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
bin_dir=$config_dir/bin
mkdir -p "$bin_dir"
work=$(mktemp -d "$bin_dir/.stream-cache.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM

url=https://github.com/PiliPili-Squad/mpv-stream-cache/releases/download/v0.2.0/$asset
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 10 --max-time 90 "$url" -o "$work/$asset"
(cd "$work" && printf '%s  %s\n' "$checksum" "$asset" | shasum -a 256 -c)
# Extract only the executable; user config and plugin scripts are never overwritten.
tar -xOzf "$work/$asset" ./bin/mpv-stream-cache > "$work/mpv-stream-cache"
chmod 755 "$work/mpv-stream-cache"
mv -f -- "$work/mpv-stream-cache" "$bin_dir/mpv-stream-cache"
printf 'Installed %s\n' "$bin_dir/mpv-stream-cache"
