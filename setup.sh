#!/bin/bash
# Odroid M1 dash (wireless Android Auto head unit) setup on Ubuntu 26.04.
#
#   cp setup.conf.example setup.conf && nano setup.conf     # Wi-Fi password etc.
#   sudo ./setup.sh system     # packages, vendor kernel 6.1, overlay, regulatory.db, services   -> reboot
#   ./setup.sh dash            # as the dash user: dash/openauto build, audio, hotspot  -> reboot
#   sudo ./setup.sh hotspot    # only the Wi-Fi hotspot (also part of dash; needs the vendor kernel running)
#   ./setup.sh check           # read-only: compares the system with what dash needs
#
# Every step skips work that is already done, so a stage can be re-run after an error.
# Background: ~/audio-setup.md and ~/autoresume.md on the first system, ubuntu26.04.md in this repo.

set -uo pipefail

REPO=$(dirname "$(realpath "$0")")
# Hardkernel's vendor kernel (MPP, Mali kbase, rockchip_canfd). The 26.04 image boots a mainline
# kernel instead (no MPP, no on-board CAN), so the vendor one is installed and selected here.
KPKG=linux-image-odroidm1
KVER=$(apt-cache show "$KPKG" 2>/dev/null | sed -n 's/^Depends:.*linux-image-\([^ ,]*\).*/\1/p' | head -1)
KVER=${KVER:-6.1.0-rockchip-odroid-arm64}
OVL_DIR=/boot/dtbs/$KVER/rockchip/overlays/odroidm1

c_ok=$'\e[32m'; c_warn=$'\e[33m'; c_err=$'\e[31m'; c_off=$'\e[0m'
step() { echo; echo "==> $*"; }
info() { echo "    $*"; }
warn() { echo "${c_warn}    WARNING: $*${c_off}"; }
die()  { echo "${c_err}ERROR: $*${c_off}" >&2; exit 1; }

# ---------------------------------------------------------------- config
[ -f "$REPO/setup.conf" ] || die "setup.conf missing: cp setup.conf.example setup.conf and fill it in"
# shellcheck source=setup.conf.example
. "$REPO/setup.conf"
: "${USER_NAME:?}" "${HOSTNAME:?}" "${COUNTRY:?}" "${KEYMAP:?}" "${WIFI_SSID:?}" "${WIFI_CHANNEL:?}" "${DASH_REPO:?}" "${DASH_BRANCH:?}"
# CAN (older setup.conf files don't have these: the values the car uses)
CAN_BITRATE=${CAN_BITRATE:-100000}
CAN_DBITRATE=${CAN_DBITRATE-500000}
[[ $CAN_BITRATE =~ ^[0-9]+$ ]] || die "CAN_BITRATE must be a number (bit/s), not '$CAN_BITRATE'"
[[ $CAN_DBITRATE =~ ^[0-9]*$ ]] || die "CAN_DBITRATE must be a number (bit/s) or empty, not '$CAN_DBITRATE'"
ETH_MAC=$(printf '%s' "${ETH_MAC:-}" | tr 'A-F' 'a-f')
if [ -n "$ETH_MAC" ]; then
    [[ $ETH_MAC =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || die "ETH_MAC must look like 00:1e:06:12:34:56, not '$ETH_MAC'"
    (( 0x${ETH_MAC:0:2} & 1 )) && die "ETH_MAC $ETH_MAC is a multicast address (first byte must be even)"
fi
id "$USER_NAME" >/dev/null 2>&1 || die "user $USER_NAME does not exist"
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)
USER_UID=$(id -u "$USER_NAME")
DASH_DIR=$USER_HOME/dash

# render SRC DST [MODE]: copy a template, filling in @USER@ @HOME@ @UID@ @COUNTRY@ @KEYMAP@
# @WIFI_SSID@ @WIFI_PSK@ @CAN_BITRATE@ @CAN_DBITRATE@. Literal replacement, so any characters in the values are safe.
# An existing, different DST is kept as DST.bak-setup (once).
render() {
    local src=$1 dst=$2 mode=${3:-644} tmp
    tmp=$(mktemp)
    R_USER=$USER_NAME R_HOME=$USER_HOME R_UID=$USER_UID R_COUNTRY=$COUNTRY R_KEYMAP=$KEYMAP \
    R_SSID=$WIFI_SSID R_PSK=${WIFI_PSK:-} R_CANBR=$CAN_BITRATE R_CANDBR=$CAN_DBITRATE awk '
        function rep(s, from, to,   out, i) {
            out = ""
            while ((i = index(s, from)) > 0) { out = out substr(s, 1, i - 1) to; s = substr(s, i + length(from)) }
            return out s
        }
        {
            $0 = rep($0, "@USER@", ENVIRON["R_USER"]);       $0 = rep($0, "@HOME@", ENVIRON["R_HOME"])
            $0 = rep($0, "@UID@", ENVIRON["R_UID"]);         $0 = rep($0, "@COUNTRY@", ENVIRON["R_COUNTRY"])
            $0 = rep($0, "@KEYMAP@", ENVIRON["R_KEYMAP"]);   $0 = rep($0, "@WIFI_SSID@", ENVIRON["R_SSID"])
            $0 = rep($0, "@WIFI_PSK@", ENVIRON["R_PSK"])
            $0 = rep($0, "@CAN_BITRATE@", ENVIRON["R_CANBR"]); $0 = rep($0, "@CAN_DBITRATE@", ENVIRON["R_CANDBR"]); print
        }' "$src" > "$tmp"
    if [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then rm -f "$tmp"; return 0; fi
    if [ -f "$dst" ] && [ ! -e "$dst.bak-setup" ]; then cp -p "$dst" "$dst.bak-setup"; info "backup: $dst.bak-setup"; fi
    mkdir -p "$(dirname "$dst")"
    install -m "$mode" "$tmp" "$dst"; rm -f "$tmp"
    info "installed $dst"
}

need_psk() {
    [ -n "${WIFI_PSK:-}" ] && return 0
    read -r -s -p "Wi-Fi hotspot password for '$WIFI_SSID' (8-63 chars): " WIFI_PSK; echo
    [ ${#WIFI_PSK} -ge 8 ] || die "password too short"
}

# Hotspot for wireless Android Auto (autoresume.md 4.3). No MAC binding, so any dongle works.
# PMF stays at the default (off): this is what the resume timings were measured with.
# Needs kernel $KVER running: its mac80211 adds a p2p0 interface that blocks wlan0 until the
# udev rule from rootfs/ removes it, so the hotspot is created in the dash stage, after the reboot.
setup_hotspot() {
    local nm=(nmcli); [ "$(id -u)" -eq 0 ] || nm=(sudo nmcli)
    if [ "$(uname -r)" != "$KVER" ]; then
        warn "running kernel $(uname -r), the Wi-Fi dongle needs $KVER: hotspot not created; reboot, then: sudo $0 hotspot"
        return 1
    fi
    # Read-only queries work without root; only "connection add" needs it.
    if nmcli -t -f NAME connection show | grep -qxF "$WIFI_SSID"; then
        info "NetworkManager connection '$WIFI_SSID' exists, left unchanged"; return 0
    fi
    if ! nmcli -t -f DEVICE device 2>/dev/null | grep -qx wlan0; then
        warn "no wlan0 (Wi-Fi dongle plugged in?): hotspot not created; plug it in, then: sudo $0 hotspot"; return 1
    fi
    need_psk
    "${nm[@]}" connection add type wifi ifname wlan0 con-name "$WIFI_SSID" autoconnect yes ssid "$WIFI_SSID" \
        802-11-wireless.mode ap 802-11-wireless.band a 802-11-wireless.channel "$WIFI_CHANNEL" \
        ipv4.method shared ipv6.method ignore \
        wifi-sec.key-mgmt wpa-psk wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp \
        wifi-sec.psk "$WIFI_PSK" >/dev/null && info "hotspot connection '$WIFI_SSID' created (5 GHz, channel $WIFI_CHANNEL)"
}

# ================================================================ stage: system (root)
# eth0's MAC: ETH_MAC from setup.conf, else one derived from the SoC serial (locally administered,
# the same on every boot and after a reinstall, different per board). Empty if neither is available.
eth_mac() {
    if [ -n "$ETH_MAC" ]; then echo "$ETH_MAC"; return; fi
    local serial
    serial=$(tr -d '\0' < /proc/device-tree/serial-number 2>/dev/null || true)
    [ -n "$serial" ] || serial=$(awk '/^Serial/{print $3}' /proc/cpuinfo)
    [ -n "$serial" ] || return 0
    echo "02:$(printf '%s' "eth0-$serial" | sha256sum | cut -c1-10 | sed 's/../&:/g; s/:$//')"
}
# flash-kernel puts the files of this directory into boot.scr (@@UBOOT_ENV_EXTRA@@). "upstream" is
# the subdirectory Hardkernel's flash-kernel uses for *-odroid-arm64 kernels (ubootenv_by_kvers).
ETHADDR_ENV=/etc/flash-kernel/ubootenv.d/upstream/50-dash-ethaddr

# install_kmod_deb NAME BUILD_SCRIPT: installs debs/NAME-$KVER_*_arm64.deb (kernel modules for the
# vendor kernel, depending on its exact package version) unless that version is installed already.
# Only warns: the system still boots, and the hotspot may use another card.
install_kmod_deb() {
    local name=$1 script=$2
    local deb=("$REPO"/debs/"$name"-"$KVER"_*_arm64.deb)
    if [ ! -e "${deb[0]}" ]; then
        warn "no debs/${name}-${KVER}_*.deb: build it with $REPO/tools/$script"
    elif dpkg-query -W -f='${Version}' "$name-$KVER" 2>/dev/null | grep -qx "$(dpkg-deb -f "${deb[0]}" Version)"; then
        info "$name already installed"
    else
        apt-get install -y "${deb[0]}" || warn "$name install failed (kernel package version changed? rebuild it with tools/$script)"
    fi
}

# Optional Wi-Fi drivers (WIFI_DRIVERS in setup.conf) and their build scripts.
WIFI_DRIVERS_KNOWN="iwlwifi-lar mt7922"
wifi_driver_script() {
    case $1 in
        iwlwifi-lar) echo build-iwlwifi.sh ;;
        mt7922)      echo build-mt7922.sh ;;
    esac
}

stage_system() {
    [ "$(id -u)" -eq 0 ] || die "run as root: sudo $0 system"

    step "Automatic updates off"
    # On a fresh image unattended-upgrades holds the dpkg lock for 30+ minutes (~180 packages, in
    # batches), and later runs would compete with dash for CPU and SD card. Updates: by hand.
    systemctl disable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
    systemctl stop apt-daily-upgrade.service apt-daily.service >/dev/null 2>&1   # finishes the current package, then exits
    local i=0
    while pgrep -f /usr/bin/unattended-upgrade >/dev/null; do
        [ $i -eq 0 ] && info "waiting for unattended-upgrade to finish its current batch..."
        i=$((i + 1)); [ $i -gt 360 ] && die "unattended-upgrade still running after 30 min"
        sleep 5
    done
    dpkg --configure -a || die "dpkg --configure -a failed"

    step "Packages"
    apt-get update
    # Upgrade before selecting the kernel: upgrades that rebuild the initramfs re-run flash-kernel.
    apt-get upgrade -y || die "apt-get upgrade failed"
    apt-get install -y git nano network-manager wireless-regdb libdrm-dev libdrm-tests iw can-utils \
        xserver-xorg xinit x11-xserver-utils x11-xkb-utils \
        device-tree-compiler gpiod ofono pulseaudio-utils dbus util-linux python3-venv systemd-coredump \
        librockchip-mpp1 librga2 gstreamer1.0-rockchip1 ${MALI_PKG:-} \
        || die "apt-get install failed"

    step "Kernel $KVER ($KPKG)"
    if [ "$(dpkg-query -W -f='${Status}' "$KPKG" 2>/dev/null)" = "install ok installed" ]; then
        info "already installed"
    else
        apt-get install -y "$KPKG" || die "kernel install failed"
    fi
    # flash-kernel always selects the highest installed version, i.e. the image's mainline kernel,
    # so the vendor kernel is forced. The mainline one is removed in the dash stage, once $KVER runs.
    if ! grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr; then
        info "boot.scr does not boot $KVER yet, running flash-kernel --force"
        flash-kernel --force "$KVER" || warn "flash-kernel failed"
        grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr || die "boot.scr still does not select $KVER"
    fi

    step "cfg80211 with regulatory.db loader (Hardkernel's $KVER build lacks it)"
    # Without it the regulatory domain stays 00 and the 5 GHz hotspot only starts after a scan.
    # The deb depends on the exact kernel package version: rebuild with tools/build-cfg80211.sh.
    install_kmod_deb cfg80211-regdb build-cfg80211.sh

    step "Optional Wi-Fi drivers (WIFI_DRIVERS): ${WIFI_DRIVERS:-none}"
    local drv
    for drv in ${WIFI_DRIVERS:-}; do
        if [ -z "$(wifi_driver_script "$drv")" ]; then
            warn "unknown WIFI_DRIVERS entry '$drv' (known: $WIFI_DRIVERS_KNOWN)"
            continue
        fi
        install_kmod_deb "$drv" "$(wifi_driver_script "$drv")"
    done
    # The patched iwlwifi hands the country to the firmware (LAR) at load time.
    if [[ " ${WIFI_DRIVERS:-} " == *" iwlwifi-lar "* ]]; then
        local conf=/etc/modprobe.d/iwlwifi-dash.conf
        if [ "$(cat "$conf" 2>/dev/null)" != "options iwlwifi lar_mcc=$COUNTRY" ]; then
            echo "options iwlwifi lar_mcc=$COUNTRY" > "$conf"
            info "wrote $conf (lar_mcc=$COUNTRY), takes effect after reboot"
        fi
    fi
    # Not selected but installed (e.g. from an earlier run): only point it out, removing a driver
    # the hotspot might be running on is left to the user.
    for drv in $WIFI_DRIVERS_KNOWN; do
        [[ " ${WIFI_DRIVERS:-} " == *" $drv "* ]] && continue
        if dpkg-query -W -f='${Status}' "$drv-$KVER" 2>/dev/null | grep -q 'install ok installed'; then
            info "$drv-$KVER is installed but not in WIFI_DRIVERS (remove with: sudo apt remove $drv-$KVER)"
        fi
    done

    step "Device tree overlay alive24 (PIN 24 held high) and /boot/config.ini"
    # After the kernel: its package owns the dtbs directory.
    [ -d "$OVL_DIR" ] || die "$OVL_DIR missing"
    local tmp; tmp=$(mktemp)
    dtc -q -I dts -O dtb -o "$tmp" "$REPO/boot/alive24.dts" || die "dtc failed"
    if cmp -s "$tmp" "$OVL_DIR/alive24.dtbo"; then info "alive24.dtbo up to date"; else install -m 644 "$tmp" "$OVL_DIR/alive24.dtbo"; info "installed $OVL_DIR/alive24.dtbo"; fi
    rm -f "$tmp"
    render "$REPO/boot/config.ini" /boot/config.ini

    step "Wi-Fi regulatory database (the Odroid one is broken)"
    local f
    for f in regulatory.db regulatory.db.p7s; do
        # Divert the wireless-regdb files so package updates can't bring the broken ones back.
        if ! dpkg-divert --list "/lib/firmware/$f" | grep -q .; then
            dpkg-divert --local --rename --divert "/lib/firmware/$f.distrib" --add "/lib/firmware/$f"
        fi
        cmp -s "$REPO/firmware/$f" "/lib/firmware/$f" || { install -m 644 "$REPO/firmware/$f" "/lib/firmware/$f"; info "installed /lib/firmware/$f"; }
    done
    if [ -f /etc/default/crda ]; then
        sed -i "s/^REGDOMAIN=.*/REGDOMAIN=$COUNTRY/" /etc/default/crda
        grep -q '^REGDOMAIN=' /etc/default/crda || echo "REGDOMAIN=$COUNTRY" >> /etc/default/crda
    fi

    step "eth0: fixed MAC address (U-Boot ethaddr)"
    # Petitboot used to read the board's MAC from the SPI flash and pass it on. With Petitboot
    # skipped (skip_spiboot=true) nothing does, the driver can't read it itself ("rk_vendor_read eth
    # mac address failed") and makes up a random one at every boot. As in the Yocto build, the boot
    # script sets U-Boot's ethaddr (unless the U-Boot environment has one), and U-Boot writes it into
    # the device tree's Ethernet node (local-mac-address, alias ethernet0 = eth0) before starting
    # Linux. The driver then owns the address, also across suspend/resume.
    # Not from userspace: the earlier netplan "macaddress" (networkd changing the MAC after boot) left
    # eth0 without DHCP after every resume.
    if [ -e /etc/netplan/02-dash-eth0-mac.yaml ]; then
        rm -f /etc/netplan/02-dash-eth0-mac.yaml
        info "removed /etc/netplan/02-dash-eth0-mac.yaml (MAC now set by U-Boot)"
    fi
    local mac
    mac=$(eth_mac)
    if [ -z "$mac" ]; then
        rm -f "$ETHADDR_ENV"
        warn "no ETH_MAC and no SoC serial: eth0 keeps a random MAC (new DHCP address every boot)"
    else
        mkdir -p "$(dirname "$ETHADDR_ENV")"
        printf '# eth0 MAC (odroidm1_setup_dash, ETH_MAC in setup.conf): U-Boot puts ethaddr into the\n# device tree (local-mac-address) before starting Linux.\nenv exists ethaddr || setenv ethaddr %s\n' "$mac" > "$ETHADDR_ENV"
        if [ -n "$ETH_MAC" ]; then info "eth0 MAC $mac (ETH_MAC)"; else info "eth0 MAC $mac (from the SoC serial)"; fi
    fi
    # Regenerate boot.scr if it doesn't match (flash-kernel also does it on every kernel update).
    if { [ -n "$mac" ] && ! grep -aq "setenv ethaddr $mac\$" /boot/boot.scr; } ||
       { [ -z "$mac" ] && grep -aq "setenv ethaddr" /boot/boot.scr; }; then
        flash-kernel --force "$KVER" || warn "flash-kernel failed"
        if [ -n "$mac" ]; then
            grep -aq "setenv ethaddr $mac\$" /boot/boot.scr && info "boot.scr sets ethaddr $mac, takes effect after reboot" \
                || warn "boot.scr still has no ethaddr line (flash-kernel ignored $ETHADDR_ENV?)"
        fi
    fi

    step "Hostname $HOSTNAME"
    if [ "$(cat /etc/hostname)" != "$HOSTNAME" ]; then
        cp -n /etc/hostname /etc/hostname.backup
        echo "$HOSTNAME" > /etc/hostname
    fi
    if grep -q '^127\.0\.1\.1' /etc/hosts; then
        sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$HOSTNAME/" /etc/hosts
    else
        printf '127.0.1.1\t%s\n' "$HOSTNAME" >> /etc/hosts
    fi

    step "User $USER_NAME: groups"
    usermod -aG dialout,audio,video,plugdev,systemd-journal "$USER_NAME"

    step "System files (rootfs/)"
    # logind drop-in replaces the old sed edits of logind.conf
    (cd "$REPO/rootfs" && find . -type f | sort) | while read -r f; do
        f=${f#./}
        case "$f" in
            etc/sudoers.d/*)
                tmp=$(mktemp); render "$REPO/rootfs/$f" "$tmp" 440
                if visudo -cqf "$tmp"; then render "$REPO/rootfs/$f" "/$f" 440; else warn "sudoers check failed for $f, not installed"; fi
                rm -f "$tmp" "$tmp.bak-setup" ;;
            usr/local/sbin/*|usr/lib/systemd/system-sleep/*)
                render "$REPO/rootfs/$f" "/$f" 755 ;;
            *)  render "$REPO/rootfs/$f" "/$f" ;;
        esac
    done
    # polkitd 127 ignores .pkla files: replaced by rootfs/etc/polkit-1/rules.d/50-dash-networkmanager.rules
    rm -f /etc/polkit-1/localauthority/50-local.d/dash-networkmanager.pkla
    systemctl daemon-reload
    systemctl enable dash.service
    # reenable: drops the links of older versions of the unit (multi-user.target, sleep.target...)
    # and hooks it onto the can0 device instead.
    systemctl reenable can-setup.service
    # networkd stops touching can0 (80-can.network: Unmanaged=yes); then can0 is set up now if the
    # vendor kernel already runs (on the first run can0 only appears after the reboot).
    networkctl reload >/dev/null 2>&1 || true
    if [ -e /sys/class/net/can0 ]; then
        systemctl restart can-setup.service || warn "can0 setup failed: journalctl -t can0-up -u can-setup"
    fi
    # eth0 stays on systemd-networkd (netplan); waiting for it only delays the boot (~6.5 s).
    # netplan's generator re-enables it at every boot (enabled-runtime), so mask it.
    systemctl mask systemd-networkd-wait-online.service >/dev/null 2>&1
    # Same for NetworkManager's: nothing here needs "online", and when the hotspot can't start
    # (e.g. on a "No IR" channel) it holds graphical.target back for its full 60 s timeout.
    systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1
    udevadm control --reload-rules

    # The hotspot is created in the dash stage: the Wi-Fi dongle needs the new kernel running.

    echo
    echo "${c_ok}System stage done.${c_off} Reboot now (vendor kernel $KVER, overlay, regulatory.db, hostname):"
    echo "    sudo reboot"
    echo "Then, logged in as $USER_NAME: $REPO/setup.sh dash"
}

# ================================================================ stage: dash (user)
stage_dash() {
    [ "$(id -un)" = "$USER_NAME" ] || die "run as $USER_NAME (not root): $0 dash"
    [ "$(uname -r)" = "$KVER" ] || die "running kernel $(uname -r), expected $KVER: reboot after 'sudo $0 system'"
    sudo -v || die "sudo needed"

    step "Remove the image's mainline kernel"
    # While it is installed, every initramfs rebuild lets flash-kernel switch boot.scr back to it.
    local old
    old=$(dpkg-query -W -f='${Status} ${Package}\n' 'linux-image-*' 2>/dev/null \
          | awk '$3=="installed" && $4 ~ /^linux-image-[0-9]/ {print $4}' | grep -vx "linux-image-$KVER")
    if [ -n "$old" ]; then
        # shellcheck disable=SC2086
        sudo apt-get purge -y $old || die "removing $old failed"
        grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr || sudo flash-kernel --force "$KVER"
    else
        info "only $KVER installed"
    fi
    grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr || die "boot.scr does not select $KVER"

    step "dash sources ($DASH_BRANCH)"
    if [ -d "$DASH_DIR/.git" ]; then
        git -C "$DASH_DIR" pull --ff-only || warn "git pull failed in $DASH_DIR: building the checkout as it is"
    else
        git clone -b "$DASH_BRANCH" "$DASH_REPO" "$DASH_DIR" || die "clone failed"
    fi

    step "Qt5 SerialBus (not packaged on 26.04)"
    # dash needs Qt5 SerialBus; Ubuntu 26.04 only packages the Qt6 one. The debs in debs/ are
    # the upstream Qt module built against 26.04's Qt 5.15 by tools/build-qt5serialbus.sh.
    # Installed before --deps, so install.sh's apt-get finds libqt5serialbus5-dev already there.
    if dpkg-query -W -f='${Status}' libqt5serialbus5-dev 2>/dev/null | grep -q 'install ok installed'; then
        info "already installed"
    else
        local sb=("$REPO"/debs/libqt5serialbus5*_arm64.deb)
        [ -e "${sb[0]}" ] || die "no debs/libqt5serialbus5*_arm64.deb: build them first with $REPO/tools/build-qt5serialbus.sh"
        sudo apt-get install -y "${sb[@]}" || die "Qt5 SerialBus debs failed to install"
    fi

    # Boost 1.90 (26.04's default) dropped io_service (1.87) and boost_system (1.89), still used by
    # aasdk, openauto and dash. 26.04 also has 1.83 (= 24.04's); the versions conflict, apt swaps them.
    export BOOST_DEV_PKG=libboost1.83-all-dev

    step "dash dependencies (install.sh --deps)"
    # --deps on its own: older install.sh versions skip the option after --deps.
    (cd "$DASH_DIR" && ./install.sh --deps) || die "install.sh --deps failed"

    # kmssink comes with the distro gstreamer1.0-plugins-bad (1.28), mppvideodec with
    # gstreamer1.0-rockchip1 (system stage). A system upgraded from the 20.04 setup still has
    # the old GStreamer packages on hold.
    if apt-mark showhold | grep -q '^libgstreamer'; then
        sudo apt-mark unhold $(apt-mark showhold | grep -E '^(lib)?gstreamer') >/dev/null && info "GStreamer packages unheld"
    fi

    step "oFono, aasdk, openauto, dash (install.sh)"
    # CMake 4 (26.04) refuses cmake_minimum_required() below 3.5, which aasdk (upstream OpenDsh)
    # still has in cmake_modules/gitversion.cmake. Older CMake ignores this variable.
    export CMAKE_POLICY_VERSION_MINIMUM=3.5
    # Distro PulseAudio 17 has the oFono headset backend, so no --pulseaudio source build.
    # Answer the questions at the end with "no": autostart.sh would write a different dash.service.
    (cd "$DASH_DIR" && yes n | ./install.sh --ofono --aasdk --openauto --dash)
    [ -x "$DASH_DIR/bin/dash" ] || die "dash was not built ($DASH_DIR/bin/dash missing)"

    step "Home files (X start, audio keeper, dash settings)"
    render "$REPO/home/.bash_profile" "$USER_HOME/.bash_profile"
    render "$REPO/home/.xinitrc" "$USER_HOME/.xinitrc" 755
    render "$REPO/home/.config/pulse/default.pa" "$USER_HOME/.config/pulse/default.pa"
    render "$REPO/home/.config/pulse/dash-audio.sh" "$USER_HOME/.config/pulse/dash-audio.sh" 755
    render "$REPO/home/.config/systemd/user/dash-audio.service" "$USER_HOME/.config/systemd/user/dash-audio.service"
    render "$REPO/home/.config/systemd/user/pulseaudio.service.d/dash.conf" "$USER_HOME/.config/systemd/user/pulseaudio.service.d/dash.conf"
    mkdir -p "$USER_HOME/.config/systemd/user/default.target.wants"
    ln -sf "$USER_HOME/.config/systemd/user/dash-audio.service" "$USER_HOME/.config/systemd/user/default.target.wants/dash-audio.service"
    systemctl --user daemon-reload 2>/dev/null || true
    # Settings are only created when missing: dash and the phone pairing write to them later.
    if [ -f "$USER_HOME/.config/openDsh/dash.conf" ]; then info "dash.conf exists, left unchanged"
    else render "$REPO/home/.config/openDsh/dash.conf" "$USER_HOME/.config/openDsh/dash.conf"; fi
    if [ -f "$DASH_DIR/openauto.ini" ]; then
        info "openauto.ini exists, left unchanged"
        local mac; mac=$(sed -n 's/^AdapterMAC=//p' "$DASH_DIR/openauto.ini")
        if [ -n "$mac" ] && [ -e /sys/class/net/wlan0/address ] && [ "${mac,,}" != "$(cat /sys/class/net/wlan0/address)" ]; then
            warn "openauto.ini AdapterMAC=$mac is not this dongle's MAC: empty it"
        fi
    else
        need_psk
        render "$REPO/home/dash/openauto.ini.template" "$DASH_DIR/openauto.ini"
    fi

    step "XVF3800 control tool (~/xvf3800/xvf)"
    if [ -x "$USER_HOME/xvf3800/xvf" ]; then
        info "already installed"
    else
        mkdir -p "$USER_HOME/xvf3800"
        [ -d "$USER_HOME/xvf3800/repo" ] || git clone --depth 1 https://github.com/respeaker/reSpeaker_XVF3800_USB_4MIC_ARRAY.git "$USER_HOME/xvf3800/repo"
        cp "$USER_HOME/xvf3800/repo/python_control/xvf_host.py" "$USER_HOME/xvf3800/xvf_host.py"
        # PEP 668: no pip into the system Python on 26.04, so a private venv.
        python3 -m venv "$USER_HOME/xvf3800/venv" || die "python3 -m venv failed (python3-venv installed?)"
        "$USER_HOME/xvf3800/venv/bin/pip" install -q pyusb libusb-package || die "pip install in the XVF3800 venv failed"
        cat > "$USER_HOME/xvf3800/xvf" <<EOF
#!/bin/bash
# Run Seeed's XVF3800 control script (copied from the official repo) in its private venv.
# Usage: ~/xvf3800/xvf PARAM            (read)
#        ~/xvf3800/xvf PARAM --values … (write; not persistent until SAVE_CONFIGURATION)
#        ~/xvf3800/xvf -l               (list all parameters)
cd / && exec "$USER_HOME/xvf3800/venv/bin/python3" -I -c 'import sys,runpy; sys.argv=["xvf_host.py"]+sys.argv[1:]; runpy.run_path("$USER_HOME/xvf3800/xvf_host.py", run_name="__main__")' "\$@"
EOF
        chmod +x "$USER_HOME/xvf3800/xvf"
    fi

    step "Wireless Android Auto hotspot"
    local hotspot_ok=1
    setup_hotspot || hotspot_ok=0

    echo
    echo "${c_ok}dash stage done.${c_off} Remaining manual steps:"
    [ $hotspot_ok -eq 1 ] || echo "${c_warn}  0. Hotspot NOT created (see warning above): sudo $0 hotspot${c_off}"
    echo "  1. sudo reboot"
    echo "  2. $REPO/setup.sh check"
    echo "  3. Pair the phone once through dash (writes LastBluetoothPair to ~/dash/openauto.ini)."
    echo "  4. Check camera devices and the vehicle plugin in dash's settings."
}

# ================================================================ stage: check (read-only)
stage_check() {
    local fails=0
    chk() {   # chk "description" command...
        local d=$1; shift
        if "$@" >/dev/null 2>&1; then echo "${c_ok}  OK  ${c_off} $d"; else echo "${c_err} FAIL ${c_off} $d"; fails=$((fails + 1)); fi
    }

    echo "System"
    chk "kernel $KVER running"                    test "$(uname -r)" = "$KVER"
    chk "boot.scr selects $KVER"                   grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr
    chk "no mainline kernel installed"             bash -c "! dpkg-query -W -f='\${Status} \${Package}\n' 'linux-image-*' 2>/dev/null | awk '\$3==\"installed\" && \$4 ~ /^linux-image-[0-9]/ {print \$4}' | grep -vqx 'linux-image-$KVER'"
    chk "automatic apt updates off"                bash -c "! systemctl is-enabled -q apt-daily-upgrade.timer"
    chk "hostname $HOSTNAME"                      test "$(hostname)" = "$HOSTNAME"
    chk "user in dialout audio video plugdev systemd-journal" bash -c "for g in dialout audio video plugdev systemd-journal; do id -nG $USER_NAME | tr ' ' '\n' | grep -qx \$g || exit 1; done"
    chk "power key suspends"                       bash -c "systemd-analyze cat-config systemd/logind.conf | grep -q '^HandlePowerKey=suspend'"
    chk "auto-login on tty1"                       grep -q -- "--autologin $USER_NAME" /etc/systemd/system/getty@tty1.service.d/override.conf
    chk "overlay alive24 enabled in /boot/config.ini" bash -c "grep -E '^overlays=' /boot/config.ini | grep -qw alive24"
    chk "alive24.dtbo present"                     test -f "$OVL_DIR/alive24.dtbo"
    chk "GPIO line alive24 held high"              bash -c "gpioinfo 2>/dev/null | grep -i alive24 | grep -q output"
    chk "regulatory.db from this repo"             cmp "$REPO/firmware/regulatory.db" /lib/firmware/regulatory.db
    chk "regulatory.db diverted from wireless-regdb" bash -c "dpkg-divert --list /lib/firmware/regulatory.db | grep -q ."
    chk "regulatory domain $COUNTRY"               bash -c "iw reg get | grep -q 'country $COUNTRY'"
    for drv in ${WIFI_DRIVERS:-}; do
        [ -n "$(wifi_driver_script "$drv")" ] || continue
        chk "Wi-Fi driver $drv installed"          bash -c "dpkg-query -W -f='\${Status}' '$drv-$KVER' | grep -q 'install ok installed'"
    done
    if [[ " ${WIFI_DRIVERS:-} " == *" iwlwifi-lar "* ]]; then
        chk "iwlwifi lar_mcc=$COUNTRY"             bash -c "grep -qx 'options iwlwifi lar_mcc=$COUNTRY' /etc/modprobe.d/iwlwifi-dash.conf"
    fi
    chk "overlay can0 enabled in /boot/config.ini" bash -c "grep -E '^overlays=' /boot/config.ini | grep -qw can0"
    chk "can0 up: ${CAN_BITRATE} bit/s${CAN_DBITRATE:+, FD ${CAN_DBITRATE} bit/s}, restart-ms" /usr/local/sbin/can0-up --check
    chk "systemd-networkd leaves can0 alone"       bash -c "networkctl list can0 --no-legend | grep -qw unmanaged"
    chk "can0 resume hook installed"               test -x /usr/lib/systemd/system-sleep/can0
    chk "dash.service enabled"                     systemctl is-enabled dash.service
    chk "can-setup.service runs when can0 appears" test -L /etc/systemd/system/sys-subsystem-net-devices-can0.device.wants/can-setup.service

    echo "Network / resume (autoresume.md)"
    chk "hotspot connection '$WIFI_SSID' (AP, 5 GHz)" bash -c "nmcli -g 802-11-wireless.mode,802-11-wireless.band connection show '$WIFI_SSID' | tr '\n' ' ' | grep -q 'ap a'"
    chk "hotspot not bound to a MAC address"      bash -c "test -z \"\$(nmcli -g 802-11-wireless.mac-address connection show '$WIFI_SSID')\""
    chk "polkit: dash may start the hotspot"       bash -c "test \$(nmcli general permissions | awk '/network-control|wifi.share.(protected|open)/ && \$2==\"yes\"' | wc -l) -eq 3"
    chk "sudoers: Wi-Fi scan abort without password" bash -c "! sudo -n /usr/sbin/iw dev wlan0 scan abort 2>&1 | grep -qi password"
    chk "iw installed"                             test -x /usr/sbin/iw
    chk "no p2p0 interface (blocks wlan0)"         test ! -e /sys/class/net/p2p0
    chk "wlan0 usable by NetworkManager"           bash -c "nmcli -t -f DEVICE,STATE device | grep -q '^wlan0:\\(disconnected\\|connected\\)'"

    echo "Video"
    chk "GStreamer kmssink"                        gst-inspect-1.0 kmssink
    chk "Rockchip MPP decoder"                     gst-inspect-1.0 mppvideodec
    local mac
    mac=$(eth_mac)
    if [ -n "$mac" ]; then
        chk "boot.scr sets eth0 MAC $mac (U-Boot ethaddr)" grep -aq "setenv ethaddr $mac\$" /boot/boot.scr
        # addr_assign_type 0: the driver's own address (from the device tree), not set from userspace
        chk "eth0 has MAC $mac from the device tree"  bash -c "test \"\$(cat /sys/class/net/eth0/address)\" = $mac && test \"\$(cat /sys/class/net/eth0/addr_assign_type)\" = 0"
    fi
    chk "no eth0 MAC override in netplan"          test ! -e /etc/netplan/02-dash-eth0-mac.yaml
    chk "eth0 resume hook installed (restarts eth0 after resume)" test -x /usr/lib/systemd/system-sleep/eth0
    chk "eth0 not managed by NetworkManager"       bash -c "nmcli -t -g GENERAL.STATE device show eth0 | grep -q '^10 '"
    chk "librockchip-mpp1 installed"               bash -c "dpkg-query -W -f='\${Status}' librockchip-mpp1 | grep -q 'install ok installed'"
    chk "/dev/mpp_service accessible to $USER_NAME" bash -c "ls -l /dev/mpp_service | grep -q ' video ' && id -nG $USER_NAME | tr ' ' '\\n' | grep -qx video && stat -c %a /dev/mpp_service | grep -q '^66'"
    chk "/dev/dma_heap/system accessible to video"   bash -c "stat -c %G:%a /dev/dma_heap/system | grep -q '^video:66'"
    chk "hantro_vpu not loaded (IRQ clash with MPP)" bash -c "! lsmod | grep -q '^hantro_vpu'"
    chk "libopenauto in /usr/local/lib"            test -e /usr/local/lib/libopenauto.so.2
    chk "dash built"                               test -x "$DASH_DIR/bin/dash"
    chk "openauto.ini AdapterMAC empty or this dongle" bash -c "m=\$(sed -n 's/^AdapterMAC=//p' '$DASH_DIR/openauto.ini'); test -z \"\$m\" || test \"\${m,,}\" = \"\$(cat /sys/class/net/wlan0/address)\""

    echo "Audio (audio-setup.md)"
    chk "PulseAudio 17 installed"                  bash -c "pulseaudio --version | grep -q '^pulseaudio 17\\.'"
    chk "pulseaudio.service drop-in (stop timeout)" test -f "$USER_HOME/.config/systemd/user/pulseaudio.service.d/dash.conf"
    chk "dash-audio.service enabled"               test -L "$USER_HOME/.config/systemd/user/default.target.wants/dash-audio.service"
    if [ "$(id -un)" = "$USER_NAME" ]; then
        chk "default sink dash_out"                bash -c "pactl info | grep -q 'Default Sink: dash_out'"
        chk "default source dash_mic"              bash -c "pactl info | grep -q 'Default Source: dash_mic'"
        chk "dash-audio.service running"           systemctl --user is-active dash-audio.service
        chk "dash.service running"                 systemctl is-active dash.service
    else
        info "(run as $USER_NAME for the PulseAudio and service checks)"
    fi
    chk "oFono running"                            systemctl is-active ofono.service
    chk "XVF3800 tool"                             test -x "$USER_HOME/xvf3800/xvf"

    echo
    if [ $fails -eq 0 ]; then echo "${c_ok}All checks passed.${c_off}"; else echo "${c_err}$fails check(s) failed.${c_off}"; fi
    return $fails
}

case "${1:-}" in
    system) stage_system ;;
    dash)   stage_dash ;;
    hotspot) step "Wireless Android Auto hotspot"; setup_hotspot ;;
    check)  stage_check ;;
    *)      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
