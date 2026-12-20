#!/bin/bash
# Build the MediaTek MT7921/MT7922 PCIe Wi-Fi driver for Hardkernel's vendor kernel, as a deb in debs/.
# For an MT7922 (e.g. MT7922A22A / AMD RZ616) M.2 card as the 5 GHz access point.
#
#   ./tools/build-mt7922.sh [KVER]       # as a normal user with sudo; default: the running kernel
#
# Hardkernel's 6.1 build has mt76 (mt76x2u etc.) but not CONFIG_MT7921E, so the card has no
# driver. This builds the three missing modules from the same source branch, unpatched:
# mt76-connac-lib, mt7921-common, mt7921e. They link against the kernel's own mt76.ko, which is
# left alone (mt76.h has no layout that depends on the new options). The firmware
# (mediatek/WIFI_*MT7922*) comes with linux-firmware.
#
# Unlike Intel cards, mt7921 takes its channel rules from cfg80211's regulatory.db (needs the
# cfg80211-regdb deb and country DE), so an access point on 36-48 starts without scanning.
#
# Same packaging as build-cfg80211.sh: modules go to /lib/modules/KVER/updates/, the deb depends
# on the exact linux-image version.

set -euo pipefail
export LC_ALL=C

REPO=$(dirname "$(dirname "$(realpath "$0")")")
OUT=$REPO/debs
KVER=${1:-$(uname -r)}
BRANCH=${BRANCH:-odroidm1-6.1.y}
WORK=${WORK:-$HOME/mt7922-build}
HDR=/usr/src/linux-headers-$KVER
KMT=/lib/modules/$KVER/kernel/drivers/net/wireless/mediatek/mt76
MODS=(mt76-connac-lib.ko mt7921/mt7921-common.ko mt7921/mt7921e.ko)

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

case "$KVER" in *-rockchip-odroid-arm64) ;; *) die "$KVER is not Hardkernel's vendor kernel (*-rockchip-odroid-arm64)";; esac
KDEB=$(dpkg-query -W -f='${Version}' "linux-image-$KVER" 2>/dev/null) || die "linux-image-$KVER not installed"
KUP=${KDEB%%-*}
[ -f "$KMT/mt76.ko" ] || die "$KMT/mt76.ko missing (kernel without mt76 core)"
if [ -f "$KMT/mt7921/mt7921e.ko" ]; then
    echo "    NOTE: $KVER already ships mt7921e.ko; this build is not needed"
fi
echo "    kernel $KVER, package $KDEB (upstream $KUP), source branch $BRANCH"

step "Build dependencies (headers $KDEB)"
sudo apt-get install -y build-essential git binutils "linux-headers-$KVER=$KDEB" || die "headers install failed"
want=$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"/\1/p' "$HDR/.config")
have=$(gcc --version | head -1)
[ "$want" = "$have" ] || echo "    WARNING: kernel built with '$want', this gcc is '$have'"
for fw in WIFI_MT7922_patch_mcu_1_1_hdr.bin WIFI_RAM_CODE_MT7922_1.bin; do
    ls /lib/firmware/mediatek/"$fw"* >/dev/null 2>&1 || echo "    WARNING: firmware mediatek/$fw missing (linux-firmware)"
done

step "Sources (mt76 from $BRANCH)"
rm -rf "$WORK"
git clone -q --depth 1 --filter=blob:none --sparse -b "$BRANCH" https://github.com/hardkernel/linux.git "$WORK"
git -C "$WORK" sparse-checkout set drivers/net/wireless/mediatek/mt76 >/dev/null
src=$(awk -F' = ' '/^VERSION/{v=$2} /^PATCHLEVEL/{p=$2} /^SUBLEVEL/{s=$2} END{print v"."p"."s}' "$WORK/Makefile")
echo "    $BRANCH at $(git -C "$WORK" log -1 --format='%h %cs') is $src"
[ "$src" = "$KUP" ] || die "branch is $src, the kernel is $KUP: sources don't match (set BRANCH to a matching ref)"
W=$WORK/drivers/net/wireless/mediatek/mt76
grep -q 'PCI_DEVICE(PCI_VENDOR_ID_MEDIATEK, 0x0616)' "$W/mt7921/pci.c" || die "mt7921/pci.c has no MT7922 (0x0616)"

step "Build"
# The options the vendor .config leaves off. Everything else in mt76/ is rebuilt too, but only
# the three new modules are packaged.
make -C "$HDR" M="$W" KCFLAGS="-I$W" -j"$(nproc)" \
    CONFIG_MT76_CONNAC_LIB=m CONFIG_MT7921_COMMON=m CONFIG_MT7921E=m modules || die "build failed"
for m in "${MODS[@]}"; do strip --strip-debug "$W/$m"; done

step "Checks"
exports() { nm "$@" | awk '$3 ~ /^__ksymtab_/ {sub("__ksymtab_","",$3); print $3}' | sort -u; }
avail=$( (awk '{print $2}' "$HDR/Module.symvers"; for m in "${MODS[@]}"; do exports "$W/$m"; done) | sort -u)
vm=$(modinfo -F vermagic "$KMT/mt76.ko")
for m in "${MODS[@]}"; do
    [ "$(modinfo -F vermagic "$W/$m")" = "$vm" ] || die "$m: vermagic differs"
    missing=$(nm -u "$W/$m" | awk '{print $2}' | sort -u | comm -23 - <(echo "$avail"))
    [ -z "$missing" ] || die "$m: symbols not exported by this kernel: $missing"
done
modinfo -F alias "$W/mt7921/mt7921e.ko" | grep -qi 'v000014C3d00000616' || die "mt7921e.ko has no MT7922 alias"
echo "    vermagic, imports and MT7922 PCI ID OK"

step "Package"
PKG=mt7922-$KVER
PKGVER=$KDEB+mt7922.1
P=$WORK/pkg
rm -rf "$P"; mkdir -p "$P/DEBIAN" "$P/lib/modules/$KVER/updates"
for m in "${MODS[@]}"; do install -m 644 "$W/$m" "$P/lib/modules/$KVER/updates/"; done
cat > "$P/DEBIAN/control" <<EOF
Package: $PKG
Source: mt7922-dash
Version: $PKGVER
Architecture: $(dpkg --print-architecture)
Maintainer: odroidm1_setup_dash <root@localhost>
Section: kernel
Priority: optional
Depends: linux-image-$KVER (= $KDEB)
Recommends: linux-firmware
Installed-Size: $(du -sk "$P/lib" | cut -f1)
Description: MediaTek MT7921/MT7922 PCIe Wi-Fi driver for $KVER
 mt76-connac-lib, mt7921-common and mt7921e from $BRANCH ($src), unpatched,
 built against the kernel's own headers. Hardkernel's build of $KVER
 leaves CONFIG_MT7921E off. Installed to /lib/modules/$KVER/updates/.
 Built by tools/build-mt7922.sh (odroidm1_setup_dash).
EOF
for s in postinst postrm; do
    printf '#!/bin/sh\nset -e\ndepmod -a %s || true\n' "$KVER" > "$P/DEBIAN/$s"; chmod 755 "$P/DEBIAN/$s"
done
mkdir -p "$OUT"
rm -f "$OUT/${PKG}"_*.deb
dpkg-deb --root-owner-group -Zxz --build "$P" "$OUT/${PKG}_${PKGVER}_$(dpkg --print-architecture).deb" >/dev/null
ls -lh "$OUT/${PKG}"_*.deb | awk '{print "    "$9" ("$5")"}'

step "Done"
echo "    Install:  sudo apt-get install $OUT/${PKG}_*.deb"
echo "    Build dir $WORK can be deleted."
