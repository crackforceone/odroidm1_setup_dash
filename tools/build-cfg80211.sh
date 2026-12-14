#!/bin/bash
# Rebuild cfg80211.ko for Hardkernel's vendor kernel with the regulatory.db loader, as a deb in debs/.
#
#   ./tools/build-cfg80211.sh [KVER]      # as a normal user with sudo; default: the running kernel
#
# Hardkernel's 6.1 build (6.1.0-rockchip-odroid-arm64) ships a cfg80211.ko without the code that
# loads /lib/firmware/regulatory.db: reg_reload_regdb() is a stub returning -ENOENT, no
# request_firmware import, no MODULE_FIRMWARE. Their source branch (odroidm1-6.1.y) and their
# .config both have it, so building net/wireless from that branch against their headers
# brings it back. Without it the regulatory domain stays "00" and the 5 GHz hotspot only starts
# after a scan (slow resume, autoresume.md).
#
# The module goes to /lib/modules/KVER/updates/, which depmod prefers over the packaged one
# (/etc/depmod.d/ubuntu.conf: "search updates ubuntu built-in"). No packaged file is touched;
# removing the deb restores the original. cfg80211 is not in the initramfs, so no rebuild there.
#
# The kernel has no MODVERSIONS, so a mismatching module would not be refused at load time.
# Hence: same source version, same compiler, Hardkernel's own headers and .config, and the deb
# depends on the exact linux-image version: apt keeps a kernel update back until this is rebuilt.

set -euo pipefail
export LC_ALL=C      # sort/comm below compare symbol lists

REPO=$(dirname "$(dirname "$(realpath "$0")")")
OUT=$REPO/debs
KVER=${1:-$(uname -r)}
BRANCH=${BRANCH:-odroidm1-6.1.y}
WORK=${WORK:-$HOME/cfg80211-build}
HDR=/usr/src/linux-headers-$KVER
ORIG=/lib/modules/$KVER/kernel/net/wireless/cfg80211.ko

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

case "$KVER" in *-rockchip-odroid-arm64) ;; *) die "$KVER is not Hardkernel's vendor kernel (*-rockchip-odroid-arm64)";; esac
KDEB=$(dpkg-query -W -f='${Version}' "linux-image-$KVER" 2>/dev/null) || die "linux-image-$KVER not installed"
KUP=${KDEB%%-*}                      # 6.1.141-202605261148~resolute -> 6.1.141
[ -f "$ORIG" ] || die "$ORIG missing"
echo "    kernel $KVER, package $KDEB (upstream $KUP), source branch $BRANCH"

step "Build dependencies (headers $KDEB)"
sudo apt-get install -y build-essential git binutils "linux-headers-$KVER=$KDEB" || die "headers install failed"
[ -f "$HDR/.config" ] || die "$HDR/.config missing"
want=$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"/\1/p' "$HDR/.config")
have=$(gcc --version | head -1)
[ "$want" = "$have" ] || echo "    WARNING: kernel built with '$want', this gcc is '$have'"

step "Sources (net/wireless from $BRANCH)"
rm -rf "$WORK"
git clone -q --depth 1 --filter=blob:none --sparse -b "$BRANCH" https://github.com/hardkernel/linux.git "$WORK"
git -C "$WORK" sparse-checkout set net/wireless >/dev/null
src=$(awk -F' = ' '/^VERSION/{v=$2} /^PATCHLEVEL/{p=$2} /^SUBLEVEL/{s=$2} END{print v"."p"."s}' "$WORK/Makefile")
echo "    $BRANCH at $(git -C "$WORK" log -1 --format='%h %cs') is $src"
[ "$src" = "$KUP" ] || die "branch is $src, the kernel is $KUP: sources don't match (set BRANCH to a matching ref)"
W=$WORK/net/wireless
grep -q 'request_firmware(&fw, "regulatory.db"' "$W/reg.c" || die "reg.c in $BRANCH has no regulatory.db loader"

# Out of tree, the Makefile's $(srctree)/$(src)/certs/*.hex wildcard finds nothing and would generate
# an empty key list: every regulatory.db would then fail the signature check. Generate it here.
(echo '#include "reg.h"'; echo 'const u8 shipped_regdb_certs[] = {'; echo | cat - "$W"/certs/*.hex
 echo '};'; echo 'unsigned int shipped_regdb_certs_len = sizeof(shipped_regdb_certs);') > "$W/shipped-certs.c"

step "Build"
make -C "$HDR" M="$W" -j"$(nproc)" modules || die "build failed"
NEW=$W/cfg80211.ko
[ -f "$NEW" ] || die "$NEW not built"
strip --strip-debug "$NEW"

step "Checks"
vm_new=$(modinfo -F vermagic "$NEW"); vm_old=$(modinfo -F vermagic "$ORIG")
[ "$vm_new" = "$vm_old" ] || die "vermagic differs: '$vm_new' vs '$vm_old'"
nm -u "$NEW" | grep -qw request_firmware || die "no request_firmware import: loader not built"
modinfo -F firmware "$NEW" | grep -qx regulatory.db || die "no MODULE_FIRMWARE regulatory.db"
sz_new=$(nm -S "$NEW" | awk '$4=="shipped_regdb_certs"{print $2}')
sz_old=$(nm -S "$ORIG" | awk '$4=="shipped_regdb_certs"{print $2}')
[ -n "$sz_new" ] && [ "$sz_new" = "$sz_old" ] || die "regdb signing keys differ (size $sz_new vs $sz_old)"
# Every symbol the new module imports must be exported by the kernel or a module of this kernel.
missing=$(nm -u "$NEW" | awk '{print $2}' | sort -u | comm -23 - <(awk '{print $2}' "$HDR/Module.symvers" | sort -u))
[ -z "$missing" ] || die "symbols not exported by this kernel: $missing"
# ... and it must export everything the old one did (mac80211, mt76 etc. link against those).
lost=$(comm -23 <(nm "$ORIG" | awk '$3 ~ /^__ksymtab_/ {sub("__ksymtab_","",$3); print $3}' | sort -u) \
                <(nm "$NEW"  | awk '$3 ~ /^__ksymtab_/ {sub("__ksymtab_","",$3); print $3}' | sort -u))
[ -z "$lost" ] || die "exports missing in the new module: $lost"
echo "    vermagic, loader, signing keys ($((16#$sz_new)) bytes), imports and exports OK"

step "Package"
PKG=cfg80211-regdb-$KVER
PKGVER=$KDEB+regdb1
P=$WORK/pkg
rm -rf "$P"; mkdir -p "$P/DEBIAN" "$P/lib/modules/$KVER/updates"
install -m 644 "$NEW" "$P/lib/modules/$KVER/updates/cfg80211.ko"
cat > "$P/DEBIAN/control" <<EOF
Package: $PKG
Source: cfg80211-regdb-dash
Version: $PKGVER
Architecture: $(dpkg --print-architecture)
Maintainer: odroidm1_setup_dash <root@localhost>
Section: kernel
Priority: optional
Depends: linux-image-$KVER (= $KDEB)
Installed-Size: $(du -sk "$P/lib" | cut -f1)
Description: cfg80211 with regulatory.db loader for $KVER
 Hardkernel's build of $KVER ships cfg80211.ko without the regulatory.db
 loader. This is net/wireless from $BRANCH ($src) built against the
 kernel's own headers, installed to /lib/modules/$KVER/updates/.
 Built by tools/build-cfg80211.sh (odroidm1_setup_dash).
EOF
for s in postinst postrm; do
    printf '#!/bin/sh\nset -e\ndepmod -a %s || true\n' "$KVER" > "$P/DEBIAN/$s"; chmod 755 "$P/DEBIAN/$s"
done
mkdir -p "$OUT"
rm -f "$OUT/${PKG}"_*.deb
dpkg-deb --root-owner-group -Zxz --build "$P" "$OUT/${PKG}_${PKGVER}_$(dpkg --print-architecture).deb" >/dev/null
ls -lh "$OUT/${PKG}"_*.deb | awk '{print "    "$9" ("$5")"}'

step "Done"
echo "    Install:  sudo apt-get install $OUT/${PKG}_*.deb  (then reload or reboot, see ubuntu26.04.md)"
echo "    Build dir $WORK can be deleted."
