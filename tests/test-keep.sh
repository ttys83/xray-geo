#!/bin/sh
# Real upstream sysupgrade -l and -b; never execute a firmware upgrade.
# Specify the already verified OpenWrt rootfs archive, NOT a directory or device.
set -eu
[ "$#" = 1 ] && [ -f "$1" ] || { echo 'usage: sh tests/test-keep.sh ROOTFS.tar.gz' >&2; exit 2; }
img=$(realpath "$1")
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sum=$(sha256sum "$img" | cut -d " " -f1)
case "$sum" in
    11c2f26b9d48c02cbdb3b63d499e1f6413ed62bcdbbea78937b12279b95acb1e) version=25.12.0;;
    abfb7f4c6d9bd0be7da610ae4eff3918a64c8c4373e9128d653adc27535e8651) version=25.12.7;;
    *) echo "Unexpected OpenWrt rootfs digest" >&2; exit 1;;
esac
fresh() { mkdir -p "$1"; tar -xzf "$img" -C "$1" --exclude=dev --exclude=./dev; mkdir -p "$1/dev" "$1/proc" "$1/tmp"; rm -f "$1/bin/mount"; cp "$tmp/mount-info" "$1/bin/mount"; }
# The sandbox itself is tmpfs. Present a normal overlay mount *listing* to the
# unmodified upstream backup code; the stub cannot mount or unmount anything.
cat >"$tmp/mount-info" <<'MOUNT'
#!/bin/sh
[ "$#" = 0 ] || exit 1
echo 'overlayfs:/overlay on / type overlay (rw)'
MOUNT
chmod 755 "$tmp/mount-info"
inside() { bwrap --bind "$1" / --dev /dev --proc /proc -- /bin/sh -eu -c "$2"; }
fresh "$tmp/a"
# Render exactly what the manager installs, without calling any service or network tool.
awk '/^\[ "\$#" -gt 0 \] \|\|/{exit} { print }' "$repo/xray-geo.sh" >"$tmp/a/tmp/functions"
inside "$tmp/a" '
 . /tmp/functions
 mkdir -p "$STATE" "${HOTPLUG%/*}" "${KEEP%/*}"
 printf "test-fixture\n" >"$SAVED"; printf "{}\n" >"$CONFIG"; : >"$STATE/rules.txt"
 printf "test\n" >"$ENGINE"; chmod 755 "$ENGINE"; ln -s "$ENGINE" "$COMMAND"
 render_manager >"$MANAGER"; chmod 755 "$MANAGER"
 render_route_hotplug >"$HOTPLUG"; render_keep >"$KEEP"; lan_device=br-lan; render_route_service >"$ROUTE"
 mode=transparent; failure_policy=fail-closed; render_firewall >"$FIREWALL"
 ln -s ../init.d/xray-geo "$START_LINK"; ln -s ../init.d/xray-geo "$STOP_LINK"
'
for pair in 'a b' 'b c'; do
    set -- $pair; from=$tmp/$1; to=$tmp/$2
    inside "$from" '
        sysupgrade -l >/tmp/checked-list
        for needle in /usr/bin/xray-geo /etc/xray-geo/manager.sh /etc/xray-geo/saved.json /etc/xray-geo/config.json /etc/xray-geo/rules.txt /etc/init.d/xray-geo /etc/init.d/xray-geo-route /etc/hotplug.d/iface/99-xray-geo /etc/rc.d/S95xray-geo /etc/rc.d/K10xray-geo /lib/upgrade/keep.d/xray-geo /etc/nftables.d/95-xray-geo.nft; do grep -Fxq "$needle" /tmp/checked-list; done
        ! grep -Eq "^/usr/bin/xray$|^/lib/modules/" /tmp/checked-list
        sysupgrade -b /tmp/checked.tgz >/dev/null
    '
    fresh "$to"; cp "$from/tmp/checked.tgz" "$to/tmp/restore.tgz"
    inside "$to" 'cd /; tar xzf /tmp/restore.tgz; test -x /usr/bin/xray-geo; test "$(readlink /etc/rc.d/S95xray-geo)" = ../init.d/xray-geo; test "$(cat /etc/xray-geo/saved.json)" = test-fixture'
done
printf 'PASS: stock OpenWrt %s sysupgrade -l, -b and archive restoration across two successive fresh roots; no image flashed.\n' "$version"
