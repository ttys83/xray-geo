#!/bin/sh
set -eu

destination=/usr/bin/xray-geo
rules=/etc/xray-geo/rules.txt
version_pattern='(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)'

fail() { printf 'xray-geo: %s\n' "$*" >&2; exit 1; }

[ "$#" -le 1 ] || fail 'usage: sh install.sh [VERSION]'
ref=main
requested_version=
if [ "$#" -eq 1 ]; then
    requested_version=${1#v}
    printf '%s\n' "$requested_version" | awk -v pattern="$version_pattern" '
        END { exit !(NR == 1 && $0 ~ ("^" pattern "$")) }
    ' || fail 'expected a version such as 1.0.0 or v1.0.0'
    ref=refs/tags/v$requested_version
fi
url=https://raw.githubusercontent.com/ttys83/xray-geo/$ref/xray-geo.sh

[ "$(id -u)" -eq 0 ] || fail 'run the installer as root'
[ ! -d "$destination" ] || fail "$destination is a directory"

tmp=$(mktemp /usr/bin/.xray-geo.XXXXXX)
lock=
trap 'rm -f "$tmp"; if [ -n "$lock" ]; then rmdir "$lock"; fi' EXIT
trap 'exit 1' HUP INT TERM

wget -O "$tmp" "$url" || fail 'download failed'
[ "$(head -n 1 "$tmp")" = '#!/bin/sh' ] && sh -n "$tmp" ||
    fail 'downloaded file is not a valid shell script'
version=$(awk -v pattern="$version_pattern" '
    /^VERSION=/ {
        count++
        value = substr($0, length("VERSION=") + 1)
    }
    END {
        if (count != 1 || value !~ ("^" pattern "$")) exit 1
        print value
    }
' "$tmp") || fail 'downloaded script has no valid version'
if [ -n "$requested_version" ] && [ "$version" != "$requested_version" ]; then
    fail "requested version $requested_version, downloaded $version"
fi
chmod 755 "$tmp"
install_lock=/var/lock/xray-geo.lock
mkdir -p /var/lock
mkdir "$install_lock" 2>/dev/null || fail "another invocation holds $install_lock"
lock=$install_lock
if [ ! -f "$rules" ]; then
    [ ! -e "$rules" ] && [ ! -L "$rules" ] || fail "$rules is not a regular file"
    (
        umask 077
        set -C
        mkdir -p "${rules%/*}" && : > "$rules"
    ) || fail "could not create $rules"
fi
mv -f "$tmp" "$destination"

printf 'Installed xray-geo %s to %s. Run xray-geo --help.\n' "$version" "$destination"
