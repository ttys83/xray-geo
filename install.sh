#!/bin/sh
# Bootstrap only. The candidate owns migration, boot registration and rollback.
set -eu
umask 077
fail() { printf 'xray-geo: %s\n' "$*" >&2; exit 1; }
ref=main
expected=
source_file=
case "${1:-}" in
    --file) [ "$#" -ge 2 ] || fail 'usage: sh install.sh --file xray-geo.sh'; source_file=$2; shift 2;;
    --state|--lan-device|'') ;;
    *)
        expected=${1#v}
        printf '%s\n' "$expected" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || fail 'invalid version'
        ref=refs/tags/v$expected; shift;;
esac
[ "$(id -u)" = 0 ] || fail 'run the installer as root'
tmp=$(mktemp /tmp/xray-geo-install.XXXXXX)
trap 'rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
if [ -n "$source_file" ]; then
    [ -f "$source_file" ] && [ ! -L "$source_file" ] || fail 'expected a regular local candidate'
    cat "$source_file" >"$tmp"
else wget -T 20 -O "$tmp" "https://raw.githubusercontent.com/ttys83/xray-geo/$ref/xray-geo.sh" || fail 'download failed'; fi
[ "$(head -n 1 "$tmp")" = '#!/bin/sh' ] && sh -n "$tmp" || fail 'invalid shell script'
version=$(awk -F= '/^VERSION=/{n++;v=$2} END{if(n!=1 || v!~/^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/)exit 1;print v}' "$tmp") || fail 'invalid candidate version'
[ -z "$expected" ] || [ "$version" = "$expected" ] || fail 'candidate version does not match the requested tag'
case "$version" in 0.*|1.[0-4].*) fail 'safe migration requires xray-geo 1.5.0 or newer; for a test branch pass its xray-geo.sh with --file';; esac
sh "$tmp" install "$@"
