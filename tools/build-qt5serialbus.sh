#!/bin/bash
# Build Qt5 SerialBus debs for Ubuntu 26.04 (arm64) and put them into debs/.
#
#   ./tools/build-qt5serialbus.sh        # as a normal user with sudo; ~15 min on the Odroid M1
#
# Ubuntu 26.04 (and Debian) only package Qt6 SerialBus, but dash is built against Qt5.
# This builds the upstream Qt module at the tag that matches the installed Qt 5.15 and packages it
# under the names dash's install.sh asks for (libqt5serialbus5, -plugins, -dev), so
# `setup.sh dash` can install them before `install.sh --deps`.
#
# SerialBus uses private Qt headers: the debs depend on the exact Qt ABI (qtbase-abi-5-15-N),
# so apt refuses a Qt update that would break them. After such an update: run this again.

set -euo pipefail

REPO=$(dirname "$(dirname "$(realpath "$0")")")
OUT=$REPO/debs
WORK=${WORK:-$HOME/qt5serialbus-build}
ARCH=$(dpkg --print-architecture)

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

step "Build dependencies"
sudo apt-get install -y build-essential git perl qtbase5-dev qtbase5-private-dev qtbase5-dev-tools \
    libqt5serialport5-dev dpkg-dev
TRIPLET=$(dpkg-architecture -qDEB_HOST_MULTIARCH)

# Qt version of the installed qtbase, e.g. 5.15.18+dfsg-1ubuntu1 -> 5.15.18
QTDEB=$(dpkg-query -W -f='${Version}' libqt5core5t64)
QTVER=$(echo "$QTDEB" | sed 's/^[0-9]*://; s/[+~-].*//')
ABI=qtbase-abi-$(echo "$QTVER" | tr . -)
TAG=v$QTVER-lts-lgpl
PKGVER=$QTVER-0dash1
apt-cache show libqt5core5t64 | grep -q "Provides:.*$ABI" || die "libqt5core5t64 does not provide $ABI"
echo "    Qt $QTVER (qtbase $QTDEB), tag $TAG, packages $PKGVER, ABI $ABI"

QMAKE=/usr/lib/qt5/bin/qmake
[ -x "$QMAKE" ] || QMAKE=$(command -v qmake) || die "qmake (Qt5) not found"
"$QMAKE" -query QT_VERSION | grep -qx "$QTVER" || die "$QMAKE is not Qt $QTVER"

step "Sources ($TAG)"
rm -rf "$WORK"; mkdir -p "$WORK"
git clone -q --depth 1 -b "$TAG" https://code.qt.io/qt/qtserialbus.git "$WORK/src"

step "Build"
mkdir -p "$WORK/build"
(cd "$WORK/build" && "$QMAKE" ../src && make -j"$(nproc)") || die "build failed"
STAGE=$WORK/stage
(cd "$WORK/build" && make install INSTALL_ROOT="$STAGE") || die "make install failed"
rm -rf "$STAGE"/usr/lib/"$TRIPLET"/qt5/examples "$STAGE"/usr/share/qt5/examples
# Like Debian's packages: no libtool archive, no debug info (the library is 8 MB with it, ~0.6 MB without).
find "$STAGE" -name '*.la' -delete
find "$STAGE" -type f \( -name '*.so*' -o -path '*/qt5/bin/*' \) -exec strip --strip-unneeded {} +

step "Packages"
# Split the installed tree: runtime library, CAN bus plugins (socketcan etc.), everything else -> -dev
mkdir -p "$WORK/pkg"
for p in libqt5serialbus5 libqt5serialbus5-plugins libqt5serialbus5-dev; do rm -rf "${WORK:?}/pkg/$p"; mkdir -p "$WORK/pkg/$p/DEBIAN"; done
(cd "$STAGE" && find . -type f -o -type l) | sed 's|^\./||' | while read -r f; do
    case "$f" in
        */libQt5SerialBus.so.5*) p=libqt5serialbus5 ;;
        */qt5/plugins/*)         p=libqt5serialbus5-plugins ;;
        *)                       p=libqt5serialbus5-dev ;;
    esac
    mkdir -p "$WORK/pkg/$p/$(dirname "$f")"
    cp -a "$STAGE/$f" "$WORK/pkg/$p/$f"
done
ls "$WORK"/pkg/libqt5serialbus5/usr/lib/"$TRIPLET"/libQt5SerialBus.so.5* >/dev/null 2>&1 || die "libQt5SerialBus.so.5 not built"
ls "$WORK"/pkg/libqt5serialbus5-plugins/usr/lib/"$TRIPLET"/qt5/plugins/canbus/*socketcan* >/dev/null 2>&1 || die "socketcan plugin not built"

ctl() {   # ctl PACKAGE DEPENDS DESCRIPTION
    cat > "$WORK/pkg/$1/DEBIAN/control" <<EOF
Package: $1
Source: qtserialbus-dash
Version: $PKGVER
Architecture: $ARCH
Maintainer: odroidm1_setup_dash <root@localhost>
Section: libs
Priority: optional
Depends: $2
Installed-Size: $(du -sk --exclude=DEBIAN "$WORK/pkg/$1" | cut -f1)
Description: $3
 Qt5 SerialBus $QTVER built from the upstream tag $TAG for dash
 (Ubuntu 26.04 only packages the Qt6 version). Built by tools/build-qt5serialbus.sh.
EOF
}
ctl libqt5serialbus5 "libqt5core5t64 (>= $QTVER), libqt5network5t64 (>= $QTVER), libqt5serialport5 (>= $QTVER), $ABI, libc6, libstdc++6" \
    "Qt 5 serial bus (CAN, Modbus) library"
ctl libqt5serialbus5-plugins "libqt5serialbus5 (= $PKGVER), $ABI" \
    "Qt 5 serial bus plugins (SocketCAN, Peak, Tiny, VirtualCAN, ...)"
ctl libqt5serialbus5-dev "libqt5serialbus5 (= $PKGVER), qtbase5-dev (>= $QTVER), libqt5serialport5-dev (>= $QTVER)" \
    "Qt 5 serial bus development files"
echo "activate-noawait ldconfig" > "$WORK/pkg/libqt5serialbus5/DEBIAN/triggers"

mkdir -p "$OUT"
rm -f "$OUT"/libqt5serialbus5*_"$ARCH".deb
for p in libqt5serialbus5 libqt5serialbus5-plugins libqt5serialbus5-dev; do
    dpkg-deb --root-owner-group -Zxz --build "$WORK/pkg/$p" "$OUT/${p}_${PKGVER}_$ARCH.deb" >/dev/null
    echo "    $OUT/${p}_${PKGVER}_$ARCH.deb ($(du -h "$OUT/${p}_${PKGVER}_$ARCH.deb" | cut -f1))"
done

step "Done"
echo "    Install:  sudo apt-get install $OUT/libqt5serialbus5*_${PKGVER}_$ARCH.deb   (setup.sh dash does this)"
echo "    Build dir $WORK can be deleted."
