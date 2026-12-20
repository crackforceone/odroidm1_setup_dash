#!/bin/bash
# Rebuild iwlwifi.ko + iwlmvm.ko for Hardkernel's vendor kernel with tools/iwlwifi-lar-dash.patch,
# as a deb in debs/. For an Intel 8265 (or 7260/3168/8260) as a 5 GHz access point.
#
#   ./tools/build-iwlwifi.sh [KVER]      # as a normal user with sudo; default: the running kernel
#
# Intel cards run "location aware regulatory" (LAR): the firmware marks every 5 GHz channel
# "no initiate radiation" until it has learned the country, normally from other access points'
# beacons in a scan (or ACPI WRDD on a laptop). In a car with no APs around a 5 GHz hotspot then
# never starts. The patch adds two iwlwifi parameters (/etc/modprobe.d/iwlwifi-dash.conf):
#
#   options iwlwifi lar_mcc=DE       keep LAR, give the firmware the country at start as if it
#                                    came from the BIOS. Try this first.
#   options iwlwifi lar_disable=1    no LAR: channels from the NVM, rules from cfg80211's
#                                    regulatory.db (needs the cfg80211-regdb deb), NVM NO_IR
#                                    dropped on non-radar 5 GHz channels. Fallback.
#
# Same packaging as build-cfg80211.sh: modules go to /lib/modules/KVER/updates/, the deb depends
# on the exact linux-image version, nothing packaged is touched.

set -euo pipefail
export LC_ALL=C

REPO=$(dirname "$(dirname "$(realpath "$0")")")
OUT=$REPO/debs
PATCH=$REPO/tools/iwlwifi-lar-dash.patch
KVER=${1:-$(uname -r)}
BRANCH=${BRANCH:-odroidm1-6.1.y}
WORK=${WORK:-$HOME/iwlwifi-build}
HDR=/usr/src/linux-headers-$KVER
KDIR=/lib/modules/$KVER/kernel/drivers/net/wireless/intel/iwlwifi

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

case "$KVER" in *-rockchip-odroid-arm64) ;; *) die "$KVER is not Hardkernel's vendor kernel (*-rockchip-odroid-arm64)";; esac
KDEB=$(dpkg-query -W -f='${Version}' "linux-image-$KVER" 2>/dev/null) || die "linux-image-$KVER not installed"
KUP=${KDEB%%-*}
[ -f "$KDIR/iwlwifi.ko" ] && [ -f "$KDIR/mvm/iwlmvm.ko" ] || die "packaged iwlwifi/iwlmvm missing in $KDIR"
[ -f "$PATCH" ] || die "$PATCH missing"
echo "    kernel $KVER, package $KDEB (upstream $KUP), source branch $BRANCH"

step "Build dependencies (headers $KDEB)"
sudo apt-get install -y build-essential git binutils "linux-headers-$KVER=$KDEB" || die "headers install failed"
want=$(sed -n 's/^CONFIG_CC_VERSION_TEXT="\(.*\)"/\1/p' "$HDR/.config")
have=$(gcc --version | head -1)
[ "$want" = "$have" ] || echo "    WARNING: kernel built with '$want', this gcc is '$have'"

step "Sources (iwlwifi from $BRANCH) + patch"
rm -rf "$WORK"
git clone -q --depth 1 --filter=blob:none --sparse -b "$BRANCH" https://github.com/hardkernel/linux.git "$WORK"
git -C "$WORK" sparse-checkout set drivers/net/wireless/intel/iwlwifi >/dev/null
src=$(awk -F' = ' '/^VERSION/{v=$2} /^PATCHLEVEL/{p=$2} /^SUBLEVEL/{s=$2} END{print v"."p"."s}' "$WORK/Makefile")
echo "    $BRANCH at $(git -C "$WORK" log -1 --format='%h %cs') is $src"
[ "$src" = "$KUP" ] || die "branch is $src, the kernel is $KUP: sources don't match (set BRANCH to a matching ref)"
git -C "$WORK" apply "$PATCH" || die "patch does not apply to $BRANCH"
W=$WORK/drivers/net/wireless/intel/iwlwifi

step "Build"
# mvm/Makefile finds iwl-trans.h etc. via $(srctree), which out of tree is the headers dir.
make -C "$HDR" M="$W" KCFLAGS="-I$W" -j"$(nproc)" modules || die "build failed"
strip --strip-debug "$W/iwlwifi.ko" "$W/mvm/iwlmvm.ko"

step "Checks"
exports() { nm "$@" | awk '$3 ~ /^__ksymtab_/ {sub("__ksymtab_","",$3); print $3}' | sort -u; }
avail=$( (awk '{print $2}' "$HDR/Module.symvers"; exports "$W/iwlwifi.ko") | sort -u)
for m in iwlwifi.ko mvm/iwlmvm.ko; do
    [ "$(modinfo -F vermagic "$W/$m")" = "$(modinfo -F vermagic "$KDIR/$m")" ] || die "$m: vermagic differs"
    missing=$(nm -u "$W/$m" | awk '{print $2}' | sort -u | comm -23 - <(echo "$avail"))
    [ -z "$missing" ] || die "$m: symbols not exported by this kernel: $missing"
    lost=$(comm -23 <(exports "$KDIR/$m") <(exports "$W/$m"))
    [ -z "$lost" ] || die "$m: exports missing: $lost"
done
cmp -s <(modinfo -F alias "$KDIR/iwlwifi.ko" | sort) <(modinfo -F alias "$W/iwlwifi.ko" | sort) || die "PCI ID list differs"
modinfo -F parm "$W/iwlwifi.ko" | grep -q '^lar_mcc:' || die "patch parameters missing"
echo "    vermagic, imports, exports, PCI IDs and parameters OK"

step "Package"
PKG=iwlwifi-lar-$KVER
PKGVER=$KDEB+lar1
P=$WORK/pkg
rm -rf "$P"; mkdir -p "$P/DEBIAN" "$P/lib/modules/$KVER/updates"
install -m 644 "$W/iwlwifi.ko" "$W/mvm/iwlmvm.ko" "$P/lib/modules/$KVER/updates/"
cat > "$P/DEBIAN/control" <<EOF
Package: $PKG
Source: iwlwifi-lar-dash
Version: $PKGVER
Architecture: $(dpkg --print-architecture)
Maintainer: odroidm1_setup_dash <root@localhost>
Section: kernel
Priority: optional
Depends: linux-image-$KVER (= $KDEB)
Installed-Size: $(du -sk "$P/lib" | cut -f1)
Description: iwlwifi/iwlmvm with lar_mcc and lar_disable for $KVER
 Intel Wi-Fi driver from $BRANCH ($src) with tools/iwlwifi-lar-dash.patch,
 so a 5 GHz access point can start without scanning first. Set
 "options iwlwifi lar_mcc=DE" (or lar_disable=1) in /etc/modprobe.d/.
 Built by tools/build-iwlwifi.sh (odroidm1_setup_dash).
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
echo "              echo 'options iwlwifi lar_mcc=DE' | sudo tee /etc/modprobe.d/iwlwifi-dash.conf"
echo "    Build dir $WORK can be deleted."
