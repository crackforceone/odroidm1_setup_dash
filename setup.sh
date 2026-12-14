#!/bin/bash
# Odroid M1 dash (wireless Android Auto head unit) setup on Ubuntu 20.04.
#
#   cp setup.conf.example setup.conf && nano setup.conf     # Wi-Fi password etc.
#   sudo ./setup.sh system     # packages, kernel, overlay, regulatory.db, services   -> reboot
#   ./setup.sh dash            # as the dash user: dash/openauto/PulseAudio 17 build, GStreamer, audio, hotspot  -> reboot
#   sudo ./setup.sh hotspot    # only the Wi-Fi hotspot (also part of dash; needs the 5.10 kernel running)
#   ./setup.sh check           # read-only: compares the system with what dash needs
#
# Every step skips work that is already done, so a stage can be re-run after an error.
# Background: ~/audio-setup.md and ~/autoresume.md on the first system.

set -uo pipefail

REPO=$(dirname "$(realpath "$0")")
KVER=5.10.198-odroid-arm64
OVL_DIR=/boot/dtbs/$KVER/rockchip/overlays/odroidm1
GST_DEB=$REPO/debs/gstreamer-kms-custom_1.22.12.1-1_arm64.deb
GST_ROCKCHIP_DEB=$(ls "$REPO"/debs/gstreamer1.0-rockchip1_*_arm64.deb 2>/dev/null | head -1)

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
id "$USER_NAME" >/dev/null 2>&1 || die "user $USER_NAME does not exist"
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)
USER_UID=$(id -u "$USER_NAME")
DASH_DIR=$USER_HOME/dash

# render SRC DST [MODE]: copy a template, filling in @USER@ @HOME@ @UID@ @COUNTRY@ @KEYMAP@
# @WIFI_SSID@ @WIFI_PSK@. Literal replacement, so any characters in the values are safe.
# An existing, different DST is kept as DST.bak-setup (once).
render() {
    local src=$1 dst=$2 mode=${3:-644} tmp
    tmp=$(mktemp)
    R_USER=$USER_NAME R_HOME=$USER_HOME R_UID=$USER_UID R_COUNTRY=$COUNTRY R_KEYMAP=$KEYMAP \
    R_SSID=$WIFI_SSID R_PSK=${WIFI_PSK:-} awk '
        function rep(s, from, to,   out, i) {
            out = ""
            while ((i = index(s, from)) > 0) { out = out substr(s, 1, i - 1) to; s = substr(s, i + length(from)) }
            return out s
        }
        {
            $0 = rep($0, "@USER@", ENVIRON["R_USER"]);       $0 = rep($0, "@HOME@", ENVIRON["R_HOME"])
            $0 = rep($0, "@UID@", ENVIRON["R_UID"]);         $0 = rep($0, "@COUNTRY@", ENVIRON["R_COUNTRY"])
            $0 = rep($0, "@KEYMAP@", ENVIRON["R_KEYMAP"]);   $0 = rep($0, "@WIFI_SSID@", ENVIRON["R_SSID"])
            $0 = rep($0, "@WIFI_PSK@", ENVIRON["R_PSK"]);    print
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
# Needs kernel $KVER running: the Wi-Fi dongle's driver (mt76x2u) only works there,
# so the hotspot is created in the dash stage, after the reboot into that kernel.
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
stage_system() {
    [ "$(id -u)" -eq 0 ] || die "run as root: sudo $0 system"

    step "Packages"
    apt-get update
    apt-get install -y git nano linux-firmware network-manager libdrm-dev iw can-utils \
        xserver-xorg xinit x11-xserver-utils x11-xkb-utils \
        device-tree-compiler gpiod ofono pulseaudio-utils dbus util-linux python3-pip systemd-coredump \
        || die "apt-get install failed"

    step "Kernel $KVER"
    if [ "$(dpkg-query -W -f='${Status}' "linux-image-$KVER" 2>/dev/null)" = "install ok installed" ]; then
        info "already installed"
    else
        dpkg -i "$REPO/debs/linux-image-${KVER}_5.10.198.deb" "$REPO/debs/linux-headers-$KVER.deb" || die "kernel install failed"
    fi
    # flash-kernel writes the default kernel version into boot.scr
    if ! grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr; then
        info "boot.scr does not boot $KVER yet, running flash-kernel"
        flash-kernel "$KVER" || warn "flash-kernel failed"
        grep -aq "fk_kvers \"$KVER\"" /boot/boot.scr || warn "boot.scr still does not select $KVER"
    fi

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
            *)  render "$REPO/rootfs/$f" "/$f" ;;
        esac
    done
    systemctl daemon-reload
    systemctl enable dash.service can-setup.service
    udevadm control --reload-rules

    # The hotspot is created in the dash stage: the Wi-Fi dongle needs the new kernel running.

    echo
    echo "${c_ok}System stage done.${c_off} Reboot now (new kernel, overlay, regulatory.db, hostname):"
    echo "    sudo reboot"
    echo "Then, logged in as $USER_NAME: $REPO/setup.sh dash"
}

# ================================================================ stage: dash (user)
stage_dash() {
    [ "$(id -un)" = "$USER_NAME" ] || die "run as $USER_NAME (not root): $0 dash"
    [ "$(uname -r)" = "$KVER" ] || warn "running kernel $(uname -r), expected $KVER: reboot after 'sudo $0 system'?"
    sudo -v || die "sudo needed"

    step "dash sources ($DASH_BRANCH)"
    if [ -d "$DASH_DIR/.git" ]; then
        git -C "$DASH_DIR" pull --ff-only || warn "git pull failed in $DASH_DIR: building the checkout as it is"
    else
        git clone -b "$DASH_BRANCH" "$DASH_REPO" "$DASH_DIR" || die "clone failed"
    fi

    step "dash dependencies (install.sh --deps)"
    # --deps on its own: older install.sh versions skip the option after --deps.
    (cd "$DASH_DIR" && ./install.sh --deps) || die "install.sh --deps failed"

    step "GStreamer 1.22 with kmssink + Rockchip MPP plugin"
    # After --deps: the custom package overwrites files of the distro GStreamer 1.16 packages it
    # replaces. Those packages are held so apt upgrades can't restore the old files.
    # (appsrc/capssetter still come from the held 1.16 plugin packages, as on the first system.)
    local want; want=$(dpkg-deb -f "$GST_DEB" Version)
    if [ "$(dpkg-query -W -f='${Version}' gstreamer-kms-custom 2>/dev/null)" = "$want" ]; then
        info "gstreamer-kms-custom $want already installed"
    else
        sudo apt-get install -y "$GST_ROCKCHIP_DEB" "$GST_DEB" || die "GStreamer debs failed to install"
    fi
    local held=() p
    for p in $(dpkg-deb -f "$GST_DEB" Replaces | tr ',' ' '); do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' && held+=("$p")
    done
    if [ ${#held[@]} -gt 0 ]; then sudo apt-mark hold "${held[@]}" >/dev/null && info "held: ${held[*]}"; fi

    step "PulseAudio 17, oFono, aasdk, openauto, dash (install.sh)"
    # Answer the questions at the end with "no": autostart.sh would write a different dash.service.
    (cd "$DASH_DIR" && yes n | ./install.sh --pulseaudio --ofono --aasdk --openauto --dash)
    [ -x "$DASH_DIR/bin/dash" ] || die "dash was not built ($DASH_DIR/bin/dash missing)"

    step "Home files (X start, audio keeper, dash settings)"
    render "$REPO/home/.bash_profile" "$USER_HOME/.bash_profile"
    render "$REPO/home/.xinitrc" "$USER_HOME/.xinitrc" 755
    render "$REPO/home/.config/pulse/default.pa" "$USER_HOME/.config/pulse/default.pa"
    render "$REPO/home/.config/pulse/dash-audio.sh" "$USER_HOME/.config/pulse/dash-audio.sh" 755
    render "$REPO/home/.config/systemd/user/dash-audio.service" "$USER_HOME/.config/systemd/user/dash-audio.service"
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
        python3 -m pip install --target "$USER_HOME/xvf3800/pylib" pyusb libusb-package
        cat > "$USER_HOME/xvf3800/xvf" <<EOF
#!/bin/bash
# Run Seeed's XVF3800 control script (copied from the official repo) with its private libs.
# Usage: ~/xvf3800/xvf PARAM            (read)
#        ~/xvf3800/xvf PARAM --values … (write; not persistent until SAVE_CONFIGURATION)
#        ~/xvf3800/xvf -l               (list all parameters)
cd / && exec python3 -I -c 'import sys,runpy; sys.path.insert(0,"$USER_HOME/xvf3800/pylib"); sys.argv=["xvf_host.py"]+sys.argv[1:]; runpy.run_path("$USER_HOME/xvf3800/xvf_host.py", run_name="__main__")' "\$@"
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
    chk "can0 up"                                  bash -c "ip link show can0 | grep -q 'state UP'"
    chk "dash.service enabled"                     systemctl is-enabled dash.service
    chk "can-setup.service enabled"                systemctl is-enabled can-setup.service

    echo "Network / resume (autoresume.md)"
    chk "hotspot connection '$WIFI_SSID' (AP, 5 GHz)" bash -c "nmcli -g 802-11-wireless.mode,802-11-wireless.band connection show '$WIFI_SSID' | tr '\n' ' ' | grep -q 'ap a'"
    chk "hotspot not bound to a MAC address"      bash -c "test -z \"\$(nmcli -g 802-11-wireless.mac-address connection show '$WIFI_SSID')\""
    chk "polkit: dash may start the hotspot"       bash -c "test \$(nmcli general permissions | awk '/network-control|wifi.share.(protected|open)/ && \$2==\"yes\"' | wc -l) -eq 3"
    chk "sudoers: Wi-Fi scan abort without password" bash -c "! sudo -n /usr/sbin/iw dev wlan0 scan abort 2>&1 | grep -qi password"
    chk "iw installed"                             test -x /usr/sbin/iw

    echo "Video"
    chk "GStreamer kmssink 1.22.12.1"              bash -c "gst-inspect-1.0 kmssink | grep -q '1.22.12.1'"
    chk "Rockchip MPP decoder"                     gst-inspect-1.0 mppvideodec
    chk "/dev/mpp_service accessible to $USER_NAME" bash -c "ls -l /dev/mpp_service | grep -q ' video ' && id -nG $USER_NAME | tr ' ' '\\n' | grep -qx video && stat -c %a /dev/mpp_service | grep -q '^66'"
    chk "distro GStreamer packages held"           bash -c "apt-mark showhold | grep -qx libgstreamer1.0-0"
    chk "libopenauto in /usr/local/lib"            test -e /usr/local/lib/libopenauto.so.2
    chk "dash built"                               test -x "$DASH_DIR/bin/dash"
    chk "openauto.ini AdapterMAC empty or this dongle" bash -c "m=\$(sed -n 's/^AdapterMAC=//p' '$DASH_DIR/openauto.ini'); test -z \"\$m\" || test \"\${m,,}\" = \"\$(cat /sys/class/net/wlan0/address)\""

    echo "Audio (audio-setup.md)"
    chk "PulseAudio 17 installed"                  test -x /opt/pulseaudio-17/bin/pulseaudio
    chk "pulseaudio.service uses 17.0"             grep -q /opt/pulseaudio-17 "$USER_HOME/.config/systemd/user/pulseaudio.service.d/pa17.conf"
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
