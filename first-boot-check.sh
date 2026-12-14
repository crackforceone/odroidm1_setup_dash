#!/bin/bash
# First-boot check for Ubuntu 26.04 on the Odroid M1 (see ubuntu26.04.md, "First-boot checklist").
# Collects what the setup.sh port depends on and writes it to first-boot-report.txt next to this script.
#
#   sudo ./first-boot-check.sh            # read-only checks + installs a few test packages
#   sudo ./first-boot-check.sh --no-install
#
# Plug in the Wi-Fi dongle, XVF3800 and the USB-C audio adapter first.
# For the CAN check: add can0 to overlays= in /boot/config.ini, reboot, run again.
REPO=$(dirname "$(realpath "$0")")
OUT=$REPO/first-boot-report.txt
INSTALL=1; [ "${1:-}" = "--no-install" ] && INSTALL=0
[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }
exec > >(tee "$OUT") 2>&1
sec() { echo; echo "################ $*"; }
run() { echo; echo "\$ $*"; bash -c "$*" </dev/null 2>&1 | head -"${LINES_MAX:-60}"; }
echo "first-boot-check $(date -Is) on $(hostname)"
sec "1. Kernel, MPP devices, boot files  -> KVER, OVL_DIR, flash-kernel step"
run "cat /etc/os-release | head -4"
run "uname -a"
run "cat /proc/cmdline"
run "ls -l /dev/mpp_service /dev/rga /dev/dri/"
run "ls -la /boot"
run "cat /boot/config.ini"
run "find / -xdev -name can0.dtbo 2>/dev/null; find /boot -name '*.dtbo' 2>/dev/null | head -5"
run "grep -a -E 'fk_kvers|overlay|config.ini' /boot/boot.scr | head -20"
run "dpkg -l | grep -E 'linux-image|flash-kernel|u-boot' "
run "dpkg-query -W -f='\${Depends}\n' linux-image-odroidm1"
run "grep -E 'CONFIG_(ROCKCHIP_MPP|MPP_SERVICE|VIDEO_HANTRO|VIDEO_ROCKCHIP_VDEC|CAN_ROCKCHIP|ROCKCHIP_CANFD|DRM_PANFROST|MALI)' /boot/config-\$(uname -r)"
sec "2. Apt sources  -> apt source setup in stage_system"
run "ls -la /etc/apt/sources.list.d/"
run "cat /etc/apt/sources.list.d/* /etc/apt/sources.list 2>/dev/null | grep -v '^#' | grep ."
run "apt-cache policy linux-image-odroidm1 librockchip-mpp1 gstreamer1.0-rockchip1 librga2"
if [ $INSTALL -eq 1 ]; then
    sec "Installing test packages"
    run "apt-get update -q | tail -3"
    LINES_MAX=15 run "DEBIAN_FRONTEND=noninteractive apt-get install -y gstreamer1.0-rockchip1 gstreamer1.0-plugins-bad gstreamer1.0-tools libdrm-tests iw gpiod pulseaudio pulseaudio-module-bluetooth binutils network-manager wireless-regdb | tail -5"
fi
sec "3. MPP + kmssink  -> GStreamer step can go, plane IDs"
run "gst-inspect-1.0 mppvideodec | grep -E 'Long-name|Version|Filename'"
run "gst-inspect-1.0 kmssink | grep -E 'Long-name|Version'"
run "gst-inspect-1.0 --version"
LINES_MAX=80 run "modetest -M rockchip -p | grep -E '^[0-9]+\s|^Planes|^CRTCs'"
run "dmesg | grep -iE 'mpp|rkvdec|vdpu|rga' | head -20"
run "for d in /sys/class/video4linux/*; do echo \$d: \$(cat \$d/name); done"
run "grep -H DRIVER /sys/class/drm/card*/device/uevent"
run "ls /usr/lib/aarch64-linux-gnu/ | grep -iE 'mali|libEGL|libGLES|rockchip_mpp|rga'"
sec "4. Wi-Fi dongle  -> firmware package, regulatory.db"
run "ip -br link"
run "lsusb"
run "dmesg | grep -iE 'mt76|firmware|cfg80211|regdom'"
run "iw list | grep -A10 'Supported interface modes'"
run "iw reg get | head -8"
run "ls -l /lib/firmware/mt7662* /lib/firmware/mediatek/mt7662* /lib/firmware/regulatory.db* 2>&1"
run "dpkg -l | grep -E 'linux-firmware|wireless-regdb'"
run "nmcli general status; nmcli device"
sec "5. CAN + GPIO  -> overlay port"
run "ip -details link show can0"
run "lsmod | grep -iE 'can|mt76'"
run "gpioinfo | grep -iE 'gpiochip|alive' ; gpioinfo 2>/dev/null | sed -n '/gpiochip2/,/gpiochip3/p' | head -40"
sec "6. Services and boot time  -> what to mask"
run "systemd-analyze"
run "systemd-analyze blame | head -25"
run "systemd-analyze critical-chain | head -25"
LINES_MAX=120 run "systemctl list-unit-files --state=enabled --no-pager"
run "snap list 2>/dev/null"
sec "7. Packages: PulseAudio/oFono/polkit/SerialBus/Qt  -> install.sh decisions"
run "apt-cache policy pulseaudio ofono polkitd python3-pip qtbase5-dev qt6-base-dev qt6-serialbus-dev libkf6bluezqt-dev qt6-multimedia-dev"
run "apt-cache search serialbus"
run "f=\$(dpkg -L pulseaudio-module-bluetooth 2>/dev/null | grep 'libbluez5-util.so\$'); echo \$f; if [ -n \"\$f\" ]; then strings \"\$f\" | grep -ci ofono; else echo libbluez5-util.so not found; fi"
run "ls /etc/polkit-1/ /etc/polkit-1/rules.d /usr/share/polkit-1/rules.d 2>&1 | head -20"
run "python3 --version; ls /usr/lib/python3*/EXTERNALLY-MANAGED 2>&1"
sec "8. Audio and Bluetooth devices"
run "aplay -l; arecord -l"
run "bluetoothctl show | head -15"
echo; echo "Report written to $OUT"
