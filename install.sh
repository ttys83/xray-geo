#!/bin/sh
set -eu

destination=/usr/bin/xray-geo
url=https://raw.githubusercontent.com/ttys83/xray-geo/main/xray-geo.sh

fail() { printf 'xray-geo: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail 'run the installer as root'
[ ! -d "$destination" ] || fail "$destination is a directory"

tmp=$(mktemp /usr/bin/.xray-geo.XXXXXX)
trap 'rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

wget -O "$tmp" "$url" || fail 'download failed'
[ "$(head -n 1 "$tmp")" = '#!/bin/sh' ] && sh -n "$tmp" ||
    fail 'downloaded file is not a valid shell script'
chmod 755 "$tmp"
mv -f "$tmp" "$destination"

printf 'Installed %s. Run xray-geo --help.\n' "$destination"
