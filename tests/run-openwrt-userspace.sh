#!/bin/sh
# Development environment only. No router, root privileges or package installs.
set -eu
cd "$(dirname "$0")/.."
case "$(uname -sm)" in 'Linux x86_64') ;; *) echo 'OpenWrt userspace runner requires x86_64 Linux' >&2; exit 1;; esac
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
rootfs=openwrt-25.12.7-x86-64-rootfs.tar.gz
if [ -n "${OPENWRT_ROOTFS_TAR:-}" ]; then cp "$OPENWRT_ROOTFS_TAR" "$t/rootfs.tgz"; else
    curl -fsSL "https://downloads.openwrt.org/releases/25.12.7/targets/x86/64/$rootfs" -o "$t/rootfs.tgz"
fi
sum=$(sha256sum "$t/rootfs.tgz" | cut -d " " -f1)
case "$sum" in
    11c2f26b9d48c02cbdb3b63d499e1f6413ed62bcdbbea78937b12279b95acb1e|abfb7f4c6d9bd0be7da610ae4eff3918a64c8c4373e9128d653adc27535e8651) ;;
    *) echo "Unexpected OpenWrt rootfs digest" >&2; exit 1;;
esac
r=$t/root; mkdir -p "$r" "$t/bin"
tar xzf "$t/rootfs.tgz" -C "$r" --exclude=./dev --exclude=dev
tool() {
    dest=$t/bin/$1; executable=$2; shift 2
    printf '#!/bin/sh\nexec "%s" --library-path "%s/lib:%s/usr/lib" "%s/%s" %s "$@"\n' \
        "$r/lib/libc.so" "$r" "$r" "$r" "$executable" "$*" >"$dest"
    chmod 755 "$dest"
}
tool ash bin/busybox ash; tool ucode usr/bin/ucode "-L '$r/usr/lib/ucode/*.so'"
tool jsonfilter usr/bin/jsonfilter; tool openwrt-uci sbin/uci
export PATH="$t/bin:$PATH" OPENWRT_UCI="$t/bin/openwrt-uci" TEST_SHELL=ash PYTHONDONTWRITEBYTECODE=1
ash -n xray-geo.sh; ash -n install.sh
python3 tests/test-routing.py
python3 tests/test-recovery.py
python3 tests/test-lifecycle.py
