# Moving dash to Ubuntu 26.04 (Odroid M1)
This lists what has to change in `setup.sh`, its templates and dash's `install.sh` to set up dash on Hardkernel's Ubuntu 26.04 server image instead of 20.04.
Status: **plan, not done yet.** The [first-boot checklist](#first-boot-checklist) ran once on the 26.04 image (2026-12-14, results in [Findings from the first run](#findings-from-the-first-run-2026-12-14)). It has to run again on the 6.1 kernel.
Way forward:
1. Tag the current state as `ubuntu-20.04`, so the 20.04 setup stays reproducible.
2. Change `setup.sh` and the templates on the git branch `ubuntu-26.04`.
3. Merge into main once the checklist passes and dash runs.
## Target
| | 20.04 (now) | 26.04 |
|---|---|---|
| Image | Hardkernel 20.04 server | [`ubuntu-26.04-server-odroidm1-20260610.img.xz`](http://ppa.linuxfactory.or.kr/images/raw/arm64/resolute/ubuntu-26.04-server-odroidm1-20260610.img.xz) ([sha256](http://ppa.linuxfactory.or.kr/images/raw/arm64/resolute/ubuntu-26.04-server-odroidm1-20260610.img.xz.sha256)) |
| Kernel | `5.10.198-odroid-arm64`, installed from `debs/` | `6.1.0-rockchip-odroid-arm64` (6.1.141, Hardkernel branch `odroidm1-6.1.y`), installed through the `linux-image-odroidm1` package. **The image ships mainline `7.0.0-odroid-arm64` instead**, so setup.sh must install 6.1 itself |
| MPP userspace | Hardkernel focal PPA + `debs/gstreamer1.0-rockchip1_*.deb` | Hardkernel repo, component `rockchip`: `librockchip-mpp1` 1.5.0, `gstreamer1.0-rockchip1`, `librga2` |
| GStreamer | custom 1.22.12 deb (kmssink) over distro 1.16 | distro 1.28.2 (has kmssink) |
| PulseAudio | 17.0 built into `/opt/pulseaudio-17` | distro 17.0 |
| Qt | 5.12 | 5.15.18, **but no Qt5 SerialBus** |
| oFono | 1.31 | 2.18 |
| GPU in Qt | Mesa without a matching driver, so software rendering | `libmali-bifrost-g52-*-x11-gbm` available |
I checked the 6.1 kernel package's config and device tree:
- **Included:** MPP (`MPP_SERVICE`, `VDPU2`, `RKVDEC2`), RGA2, VOP2, Mali bifrost, `mt76x2u`, `rockchip_canfd`, USB audio.
- **Device tree:** HDMI is enabled, can0 is disabled (turned on by the `can0` overlay as today), and PCIe `pcie@fe280000` is enabled.
- **No custom kernel is needed.**
- **Fallback kernel:** `linux-image-5.10.0-rockchip-odroid-arm64` (5.10.198) exists for 26.04 in the same repo (component `rk3568`).
## setup.sh
### Header (lines 16–19)
- `KVER`: `6.1.0-rockchip-odroid-arm64`. Read it from the dependency of `linux-image-odroidm1` (`apt-cache show linux-image-odroidm1 | grep ^Depends`, or `dpkg-query` once it is installed) instead of hard-coding it. Don't use `uname -r`: the image boots 7.0 until the first reboot.
- `OVL_DIR`: `/boot/dtbs/$KVER/rockchip/overlays/odroidm1`. `boot.scr` (flash-kernel) loads `${prefix}dtbs/${fk_kvers}/rockchip/overlays/${board}/<name>.dtbo`, with `board=odroidm1`. `/boot/overlays` is a symlink to the current kernel's overlay folder.
  - Confirm on 6.1 that `can0.dtbo` is there (7.0 has none).
- `GST_DEB`, `GST_ROCKCHIP_DEB`: remove.
### stage_system: packages (lines 100–103)
- Add from the Hardkernel repo:
  - `librockchip-mpp1`, `librga2`, `gstreamer1.0-rockchip1`
  - `libmali-bifrost-g52-g24p0-x11-gbm` (the 6.1 kernel driver is DDK g25p0, so g24p0 is the closest userspace): check that Xorg works with it. `mali-bifrost-x11-driver` is an alternative
- Add from Ubuntu: `python3-usb` (XVF tool), `libdrm-tests` (`modetest` for plane IDs).
- Add from Ubuntu: `network-manager` (not on the server image, which uses netplan + systemd-networkd) and `wireless-regdb` (not installed, so there is no `regulatory.db`).
  - Hand Wi-Fi to NetworkManager: a netplan file with `renderer: NetworkManager` (or keep eth0 on networkd and let NM manage only wlan0). Disable `systemd-networkd-wait-online.service` (5.6 s at boot).
- Apt sources: nothing to do. The image already has `ppa-linuxfactory-or-kr.sources` with `main rk3568 rockchip`. The old `ppa-linuxfactory-or-kr.list.bak` is ignored by apt and can be deleted.
- MT7612U firmware: already present (`linux-firmware-mediatek`, `mediatek/mt7662u*.bin.zst`), and `mt76x2u` loads it on 7.0. Re-check on 6.1, since the kernel must support zstd-compressed firmware.
### stage_system: kernel (lines 105–116)
- Remove the `dpkg -i debs/linux-*` step and the files `debs/linux-image-*`, `debs/linux-headers-*`.
- Instead: `apt-get install linux-image-odroidm1`, then `flash-kernel --force $KVER`, then check that `/boot/boot.scr` has `setenv fk_kvers "$KVER"`. A reboot is needed before stage_dash. Stop there if `uname -r` ≠ `$KVER`.
  - **flash-kernel always picks the highest installed kernel version.** With mainline 7.0 installed it prints `Ignoring old or unknown version 6.1.0-rockchip-odroid-arm64 (latest is 7.0.0-odroid-arm64)` and leaves boot.scr on 7.0. Every later initramfs rebuild (systemd/udev updates) switches it back again.
  - So: run `apt-get upgrade` before `flash-kernel --force`, and purge `linux-image-7.0.0-odroid-arm64` once 6.1 has booted.
  - First boot: the image's unattended-upgrades holds the dpkg lock for 30+ minutes (~180 packages, batch-by-batch). In setup.sh stop it first (`systemctl stop apt-daily-upgrade.service`, `systemctl disable --now apt-daily.timer apt-daily-upgrade.timer`, wait for `unattended-upgrade` to exit), then `apt-get upgrade` in one pass.
- `flash-kernel` / `fk_kvers`: keep this step. The 26.04 image boots through flash-kernel (`flash-kernel 3.99`, `boot.scr` sets `fk_kvers`).
- Keep `linux-image-7.0.0-odroid-arm64` as a fallback until 6.1 is proven, then purge it (see above: while it is installed, flash-kernel keeps switching back to 7.0).
### stage_system: overlays (lines 118–125)
- `alive24.dts` (gpio-hog `gpio2` pin 26) should compile unchanged. Confirm with `gpioinfo` on 6.1.
- New, optional: `boot/nopcie.dts` disables `pcie@fe280000`. No NVMe is fitted, and the failed PCIe link costs ~0.75 s at boot.
- `boot/config.ini`: keep it. The 26.04 image uses the same format (`[generic]` with `overlays=`, `overlay_profile=`, `overlay_resize=`). The image default is `overlays="i2c0 i2c1 spi0"`. The overlay names `i2c0`, `can0` exist in 6.1 (to confirm on the image).
### stage_system: Wi-Fi regulatory database (lines 127–139)
- 26.04 has `wireless-regdb` 2026.02.04 and no `crda` package, so the `/etc/default/crda` block does nothing.
- Test first whether the stock `regulatory.db` works (`iw reg get` shows `country DE`, and the 5 GHz AP on channel 36 comes up).
  - If it does: remove the divert, `firmware/` and its check.
  - Keep `rootfs/etc/modprobe.d/wireless-regdb.conf` either way.
### stage_dash: GStreamer (lines 196–210)
- Remove the whole step, including `apt-mark hold`. kmssink comes with distro `gstreamer1.0-plugins-bad` (installed by `install.sh --deps`), and `gstreamer1.0-rockchip1` comes from the packages step.
- On a machine upgraded from the 20.04 setup, run `apt-mark unhold` once. A fresh image doesn't need this.
### stage_dash: install.sh call (line 214)
- Drop `--pulseaudio` (see dash's install.sh below): `install.sh --ofono --aasdk --openauto --dash`.
### stage_dash: XVF3800 tool (lines 240–257)
- `python3 -m pip install --target` may be refused on 26.04 (PEP 668, "externally-managed-environment").
- Use apt's `python3-usb` instead. Install `libusb-package` only if `xvf_host.py` really needs it, then into a venv (`python3 -m venv ~/xvf3800/venv`).
- Adapt the `~/xvf3800/xvf` wrapper to match.
### stage_check (lines 272–331)
- `kernel $KVER running`: new KVER.
- `GStreamer kmssink 1.22.12.1`: change to "kmssink present" (`gst-inspect-1.0 kmssink`).
- `distro GStreamer packages held`: remove.
- `PulseAudio 17 installed` / `pulseaudio.service uses 17.0`: change to "pulseaudio --version is 17.x" and remove the `pa17.conf` check.
- New: `librockchip-mpp1` installed. Optional: no `DRI2: failed to authenticate` in dash's log (GPU in use).
- The polkit check stays as it is (it reads `nmcli general permissions`).
## Templates
| File | Change |
|---|---|
| `rootfs/etc/polkit-1/localauthority/50-local.d/dash-networkmanager.pkla` | **Replace.** polkitd 127 ignores `.pkla` files. New file `rootfs/etc/polkit-1/rules.d/50-dash-networkmanager.rules` (below). Install it with mode 644, root-owned |
| `rootfs/etc/systemd/system/can-setup.service` | `ifconfig can0 up` → `ip link set can0 up` (`net-tools` is not installed on server). **Don't** use `80-can.network` with a `[CAN]` section instead: on the 6.1 vendor kernel networkd fails with "Failed to set CAN interface configurations: Operation not supported" and at resume takes can0 down and leaves it down. Now: `can0-up` run by the unit (when can0 appears) and a system-sleep hook, networkd `Unmanaged=yes` for can0 |
| `rootfs/etc/udev/rules.d/60-rockchip-mpp.rules` | Keep. Check the device names on 6.1 (`/dev/mpp_service`, `/dev/rga`) |
| `rootfs/etc/NetworkManager/conf.d/*`, `sudoers.d`, `logind.conf.d`, `getty@tty1` override, other udev rules | Unchanged |
| `home/.config/pulse/default.pa` | Check against the distro PulseAudio 17 `default.pa`. Remove `module-rescue-streams` (logged as obsolete) |
| `home/.config/pulse/dash-audio.sh`, `dash-audio.service` | Remove references to `/opt/pulseaudio-17` and `pa17` if there are any |
| `~/.config/systemd/user/pulseaudio.service.d/pa17.conf` (written by install.sh) | Not needed any more. Keep `TimeoutStopSec=5` in a new drop-in `home/.config/systemd/user/pulseaudio.service.d/dash.conf` |
| `home/.xinitrc`, `.bash_profile`, `openDsh/dash.conf`, `openauto.ini.template` | Unchanged. Plane IDs may change, see below |
polkit rule for the hotspot (replaces the `.pkla`, `@USER@` is filled in by `render()`):
```js
// Allow dash (user @USER@) to start its Wi-Fi hotspot via NetworkManager
polkit.addRule(function(action, subject) {
    if (subject.user == "@USER@" &&
        (action.id == "org.freedesktop.NetworkManager.network-control" ||
         action.id == "org.freedesktop.NetworkManager.wifi.share.protected" ||
         action.id == "org.freedesktop.NetworkManager.wifi.share.open")) {
        return polkit.Result.YES;
    }
});
```
In `stage_system`'s rootfs loop, the `.rules` file can go through the normal `render` with mode 644.
## dash repo: install.sh
Checked against Ubuntu 26.04's arm64 package lists. Everything in the dependency list exists except:
| Package | 26.04 |
|---|---|
| `librtaudio6` | renamed to `librtaudio7` |
| `libqt5serialbus5-dev`, `libqt5serialbus5-plugins` | **missing**. Only Qt6 SerialBus 6.10 is packaged |
| `qt5-default` (added for Debian ≠ bullseye) | doesn't exist. Make sure that branch is not taken on Ubuntu |
**Qt5 SerialBus is the biggest blocker:** dash's `CMakeLists.txt` requires `Qt5 ... SerialBus`. Options:
1. **Chosen:** build the upstream Qt module as debs with `tools/build-qt5serialbus.sh` (run as a normal user with sudo, ~15 min on the M1). Debian and Ubuntu no longer have the Qt5 `qtserialbus-opensource-src` source package (pool 404, checked 2026-12-14), so the script clones tag `v<qtbase version>-lts-lgpl` (`v5.15.18-lts-lgpl`) from `https://code.qt.io/qt/qtserialbus.git`, builds it with qmake, and packages `libqt5serialbus5`, `libqt5serialbus5-plugins`, `libqt5serialbus5-dev` (version `5.15.18-0dash1`) into `debs/`. `setup.sh dash` installs them before `install.sh --deps`, so install.sh stays unchanged. The debs depend on `qtbase-abi-5-15-18` (SerialBus uses private Qt headers), so apt refuses a Qt update that would break them. After a Qt 5.15 version change: run the script again and commit the new debs.
2. Make SerialBus optional in dash, if the vehicle or CAN plugins can use SocketCAN directly.
3. **Port dash and openauto to Qt6** (6.10 on 26.04, all modules packaged, including `qt6-serialbus-dev` and KF6 `libkf6bluezqt-dev`). This is the long-term fix, because Qt5 will leave Ubuntu after 26.04. Effort, based on a scan of the sources (dash: 84 C++ files, openauto: 59, no QML files):
   | Area | Hits | Qt6 work |
   |---|---|---|
   | QtMultimedia camera (`QCameraInfo` 18, `QCamera` 8, `QCameraImageCapture` 4, `QMediaPlaylist` 5, `QMediaPlayer` 16, `QVideoFrame` 6) | dash camera/media pages | **Largest part.** Qt6 Multimedia was rewritten: `QMediaDevices`, `QImageCapture`, `QMediaCaptureSession`, no playlists. The video paths that run through GStreamer/kmssink are not affected |
   | `QAudioOutput`/`QAudioInput` | openauto, 2 each | Rename to `QAudioSink`/`QAudioSource`, small API changes. Only matters if openauto uses the Qt audio backend instead of RtAudio |
   | BluezQt (58) | dash Bluetooth | KF5 → KF6 BluezQt: mostly the same API |
   | QtBluetooth, QtSerialBus (`QCanBus*` 42), QSerialPort | dash, openauto | Little to no change |
   | `QRegExp` (3) | dash | → `QRegularExpression` |
   | CMake | both | `Qt5::` → `Qt6::`, `find_package(Qt6 ...)`, plus the Multimedia/Widgets module names |
   Estimate: a few days for build and CMake changes and the simple renames, plus 1–2 weeks for the camera/media rewrite and testing. Qt6 runs well with `libmali`, or in software when there's no GPU. Recommended order: first get dash running on 26.04 with Qt5 + self-built qtserialbus (option 1), then port to Qt6 on its own branch.
Other install.sh points:
- `--pulseaudio`: on 26.04, skip the build and use distro PulseAudio 17.0.
  - **Condition:** the distro build must have the oFono headset backend (`-Dbluez5-ofono-headset=true`), needed for wideband mSBC calls through oFono. Check it with the checklist.
  - If it is missing, keep the source build.
- `--ofono`: oFono 1.31 → 2.18 is a major version jump. Retest HFP calls.
  - Without `/opt/pulseaudio-17` the `headset=ofono` sed now edits `/etc/pulse/default.pa`. That is intended, but your own `~/.config/pulse/default.pa` must also load `module-bluetooth-discover headset=ofono`.
- `--aasdk`, `--openauto`: expect build fixes for GCC 15, Boost 1.90 (deprecated `io_service`, `deadline_timer` …) and protobuf 3.21.
## Display and video
- kmssink `plane-id`: the DRM plane IDs may differ under 6.1. Get them with `modetest -M rockchip -p` and update dash's settings or code (`src/app/pages/camera.cpp`, openauto's GSTVideoOutput).
- Check that kmssink can still set an overlay plane while Xorg holds the display (DRM master), as on 5.10.
- With libmali installed: the `libEGL warning: DRI2: failed to authenticate` message should disappear, and Qt should render on the GPU (lower CPU load, faster QML start).
## Boot time (optional, after dash works)
- Cmdline: no `fsck.mode=force` (costs ~5 s today).
- Initramfs: none, or a minimal one.
- Overlay `nopcie`.
- `systemctl mask`/`disable` services dash doesn't need. Enabled on the image, by `systemd-analyze blame` cost: `fwupd`/`fwupd-refresh` (21 s), `man-db.timer` (18 s), `fstrim` (17 s), `snapd*` + `snapd.seeded` (16 s; `snap list` is empty), `update-notifier-download`/`-motd` (16 s), `dpkg-db-backup` (10 s), `e2scrub_reap` (9 s), `pollinate` (9 s), `apport` (9 s), `motd-news` (8 s), `ModemManager` (5 s), `xfs_scrub_all`, `multipathd`, `open-iscsi`/`iscsid.socket`, `open-vm-tools`/`vgauth`, `lxd-installer.socket`, `ubuntu-advantage`/`ua-*`, `unattended-upgrades`, `udisks2`, `sysstat`. No cloud-init on this image. Measure again once the boot has finished (`systemd-analyze` wasn't done yet during the first run).
- Expected: ~10–14 s from power-on to the dash UI (now ~24–27 s).
## First-boot checklist
**The short way:** `first-boot-check.sh` in this repo runs all of the checks below and writes `first-boot-report.txt`. Indent it with normal spaces only: a copy with non-breaking spaces (U+00A0) skips the install block with `: command not found`.

On 26.04 run it twice: once on the image's 7.0 kernel, and again after `sudo apt-get install linux-image-odroidm1` and a reboot into 6.1:
```bash
# on the 26.04 system
git clone https://github.com/crackforceone/odroidm1_setup_dash && cd odroidm1_setup_dash
sudo ./first-boot-check.sh          # --no-install: skip installing the test packages
# for can0: add can0 to overlays= in /boot/config.ini, reboot, run it again
```
Then, in a new Claude Code chat on the 26.04 system, from the repo folder:
> Read ubuntu26.04.md and first-boot-report.txt, then adapt setup.sh for Ubuntu 26.04 on the branch ubuntu-26.04.
The individual commands, with the change each one decides:
```bash
# 1. Kernel, MPP devices, boot files             -> KVER, OVL_DIR, flash-kernel step
uname -r; cat /proc/cmdline
ls -l /dev/mpp_service /dev/rga /dev/dri/
ls /boot; cat /boot/config.ini
find / -name can0.dtbo 2>/dev/null
grep -a fk_kvers /boot/boot.scr
# 2. Apt sources                                  -> apt source setup in stage_system
ls /etc/apt/sources.list.d/; cat /etc/apt/sources.list.d/*
apt-cache policy linux-image-odroidm1 librockchip-mpp1 gstreamer1.0-rockchip1
# 3. MPP + kmssink                                -> GStreamer step can go
sudo apt-get update
sudo apt-get install -y gstreamer1.0-rockchip1 gstreamer1.0-plugins-bad gstreamer1.0-tools libdrm-tests
gst-inspect-1.0 mppvideodec | grep -E 'Long-name|Version'
gst-inspect-1.0 kmssink | grep -E 'Long-name|Version'
sudo modetest -M rockchip -p | grep -E '^[0-9]|^Planes'
# 4. Wi-Fi dongle                                 -> firmware package, regulatory.db
ip link
sudo dmesg | grep -iE 'mt76|firmware'
iw list | grep -A10 'Supported interface modes'
iw reg get | head -5
# 5. CAN + GPIO (after: overlays="i2c0 can0" in /boot/config.ini, reboot) -> overlay port
ip -details link show can0
sudo gpioinfo | head -40
# 6. Services and boot time                       -> what to mask
systemd-analyze; systemd-analyze blame | head -20
systemctl list-unit-files --state=enabled --no-pager
# 7. Packages: PulseAudio/oFono/polkit/SerialBus  -> install.sh decisions
apt-cache policy pulseaudio ofono polkitd python3-pip
apt-cache search serialbus
sudo apt-get install -y pulseaudio pulseaudio-module-bluetooth
strings $(dpkg -L pulseaudio-module-bluetooth | grep 'libbluez5-util.so$') | grep -ci ofono
```
## Findings from the first run (2026-12-14)
The run was on the stock image, kernel `7.0.0-odroid-arm64` (7.0.6). The test-package install was skipped (script copy with non-breaking spaces), so GStreamer, modetest, iw, gpioinfo and the oFono check are still open.
- **Kernel:** the image boots mainline 7.0, not 6.1. `linux-image-odroidm1` (→ `linux-image-6.1.0-rockchip-odroid-arm64` 6.1.141) and `linux-image-5.10.0-rockchip-odroid-arm64` are installable. Mainline 6.18/7.1/7.2 are also in the repo.
- **On 7.0 the dash plan doesn't work, so use 6.1:**
  - No `/dev/mpp_service`, `/dev/rga`. Video runs through mainline V4L2 (`/dev/video0` rockchip-rga, `/dev/video1` rk3568-vpu-dec, `/dev/video2` vepu-enc), so `mppvideodec` would have nothing to drive.
  - GPU: `panfrost` (Mesa), not the Mali kbase driver, so `libmali` won't work.
  - `CONFIG_CAN_ROCKCHIP_CANFD` is not set, and there is no `can0.dtbo` (only `mcp2515*`/`mcp2517fd` SPI CAN overlays).
  - A mainline-kernel route would need V4L2 stateless decoding (`v4l2slh264dec`) in dash/openauto, Mesa instead of libmali, and an SPI/USB CAN adapter. Keep it only as a long-term option.
- **Kernel install (later the same day):** `linux-image-odroidm1` installs 6.1.141 with `can0.dtbo` in `/boot/dtbs/6.1.0-rockchip-odroid-arm64/rockchip/overlays/odroidm1/`, but flash-kernel kept boot.scr on 7.0 ("latest is 7.0.0"). Needs `flash-kernel --force 6.1.0-rockchip-odroid-arm64`.
- **Boot:** flash-kernel + `boot.scr` (`fk_kvers`), overlays from `/boot/dtbs/$fk_kvers/rockchip/overlays/odroidm1/`, `config.ini` unchanged in format. The cmdline still has `fsck.mode=force`.
- **Apt:** Hardkernel repo with `main rk3568 rockchip` is already configured.
- **Wi-Fi:** `mt76x2u` loads with the firmware from `linux-firmware-mediatek`. `wireless-regdb` and NetworkManager are missing.
- **Packages:** polkitd 127, PulseAudio 17.0, oFono 2.18, Qt 5.15.18, qt6-serialbus 6.10.2, python3-pip 25.1 (universe), as expected.
- The open items were checked in the second run on 6.1, below.

## Findings from the second run on 6.1 (2026-12-14)
Kernel `6.1.0-rockchip-odroid-arm64` (6.1.141), selected with `flash-kernel --force`. Ubuntu is now 26.04.1 after `apt-get upgrade`. The test packages installed this time.
- **MPP works:** `/dev/mpp_service` and `/dev/rga` exist (`mpp_service`, `rga2 3.2` in dmesg). `mppvideodec` is there (`gstreamer1.0-rockchip1` 1.14.4), along with `librockchip_mpp.so.1` and `librga.so.2`. Both device nodes are `crw------- root root`, so keep `60-rockchip-mpp.rules`.
- **kmssink:** distro GStreamer 1.28.2 has it, so the custom GStreamer step can go.
- **DRM planes** (`modetest -M rockchip -p`): one CRTC `74` (1920x1200). Plane `58` is the primary plane in use. Overlay planes `82`, `98`, `114`, `130`, `146` are free, all `possible_crtcs 0x1`. Compare these with the plane IDs dash/openauto use today.
- **GPU:** the vendor Mali kbase driver is loaded (`/dev/mali0`, DDK `g25p0`), so Mesa/panfrost isn't used. Use the closest userspace, `libmali-bifrost-g52-g24p0-x11-gbm`, instead of `g13p0` (both are in the repo; test whether Xorg/Qt start with it).
- **CAN:** `CONFIG_CAN_ROCKCHIP=m`, and `can0.dtbo` exists. No `can0` yet, because the overlay isn't enabled in this run.
- **GPIO:** `gpio2` line 26 (`PIN_24`) is taken by the image's default `spi0` overlay (`consumer="spi0 CS0"`). The `alive24` gpio-hog needs that pin, so `config.ini` must not list `spi0`. setup.sh's own `config.ini` replaces the image default anyway.
  - **Never remove `spi0` without enabling `alive24` in the same step.** The idle-high SPI chip-select happens to look like a valid alive signal to the ESP32. With `overlays="i2c0 can0"` the pin floats, and after ~1 min the ESP32 presses the power button and the M1 shuts down (seen twice on 2026-12-14). Stopgap until the overlay is installed: `sudo gpioset -z -c gpiochip2 26=1`.
  - `dtc` isn't on the server image: add `device-tree-compiler` to the stage_system packages, before the overlay step.
- **`genirq: Flags mismatch irq 84 … (fdea0000.video-codec) vs. (fdea0400.vdpu)`** on every 6.1 boot: the mainline `hantro_vpu` driver and the vendor MPP `vdpu` share the decoder interrupt. MPP wins and hantro gives up, so the message is harmless. To silence it, add `blacklist hantro_vpu` to a new `rootfs/etc/modprobe.d/` file.
- **Wi-Fi:** `wireless-regdb` 2026.05.30 installed, `regulatory.db` present. `iw reg get` shows `country 00`. The AP and monitor modes are supported.
  - **Hardkernel's 6.1 `cfg80211.ko` can't load any `regulatory.db`:** the loader is compiled out of their binary (`reg_reload_regdb` is a stub returning `-ENOENT`, no `request_firmware` import, no `MODULE_FIRMWARE`), although their source branch `odroidm1-6.1.y` (6.1.141) and their `.config` both have it. The same goes for their 26.04 5.10 kernel (`5.10.0-rockchip`, which also lacks `mt76x2u`). The 20.04 kernel `5.10.198-odroid` had the loader.
  - Effect: `iw reg set DE` is accepted but the domain stays `00`, `iw reg reload` fails with `No such file or directory (-2)`, channel 36 is `PASSIVE-SCAN`, and the hotspot only starts after a scan (slow resume).
  - Fix: `tools/build-cfg80211.sh` rebuilds `net/wireless` from `odroidm1-6.1.y` against Hardkernel's own headers (same gcc 15.2.0-16ubuntu1). It checks vermagic, the loader, the signing keys, imports and all 146 exports against the shipped module, and packages it as `debs/cfg80211-regdb-<KVER>_<kernel version>+regdb1_arm64.deb` into `/lib/modules/<KVER>/updates/` (preferred by depmod; cfg80211 isn't in the initramfs). The deb depends on the exact kernel package version, so apt keeps a kernel update back until it's rebuilt. `setup.sh system` installs it.
  - Verified 2026-12-14: `country DE: DFS-ETSI`, both X.509 regdb certs loaded, channel 36 without `PASSIVE-SCAN`, hotspot up as AP on channel 36 right after boot.
  - Hot-swapping cfg80211 needs `systemctl restart wpa_supplicant NetworkManager` afterwards (stale nl80211 state, `Driver does not support AP mode`). Not an issue after a reboot.
  - On 6.1 the vendor `mac80211` (Rockchip/Android patch, `p2p%d` in `mac80211.ko`) adds a `p2p0` interface on every Wi-Fi phy, with the same MAC as `wlan0`. wpa_supplicant grabs `p2p0` first and then fails on `wlan0` (`wpa_supplicant couldn't grab this interface`). NetworkManager gives up after 5 tries, so `wlan0` stays `unavailable` and there is no hotspot.
  - Fix: new `rootfs/etc/udev/rules.d/70-no-p2p0.rules` with `ACTION=="add", SUBSYSTEM=="net", KERNEL=="p2p0", RUN+="/usr/sbin/iw dev p2p0 del"`, plus `unmanaged-devices=interface-name:p2p0` in NM's `dash.conf` as a backup. Manual test: `sudo iw dev p2p0 del && sudo systemctl restart NetworkManager`.
- **NetworkManager:** installed. netplan still has `renderer: networkd` for eth0, so NM leaves eth0 `unmanaged`. Both `systemd-networkd-wait-online` (6.5 s, the longest unit) and `NetworkManager-wait-online` are enabled.
- **PulseAudio:** distro 17.0 has the oFono backend (35 `ofono` strings in `libbluez5-util.so`), so drop the `--pulseaudio` source build.
- **polkit:** `/etc/polkit-1/rules.d/` exists and is empty, so the `.rules` file plan works.
- **Python:** 3.14.4 with `EXTERNALLY-MANAGED`, so PEP 668 applies (venv/apt plan for the XVF3800 tool).
- **Audio cards:** 0 USB-C headphone adapter, 1 reSpeaker XVF3800, 2 HDMI, 3 rk817 codec. Check that `dash-audio.sh` doesn't depend on card numbers.
- **Bluetooth:** this run had a Realtek dongle (`2b89:6275`) instead of the CSR one (`0a12:0001`) from the first run. It works: controller powered, firmware from `linux-firmware-realtek`.
- **Boot:** 25.3 s (kernel 11.2 s, incl. `fsck.mode=force`; userspace 14.1 s). Without the first-boot jobs, the slowest units are `systemd-networkd-wait-online` 6.5 s, `snapd.seeded` 2.3 s, `snapd` 1.8 s, `e2scrub_reap` 1.5 s, `apport` 1.1 s, `udisks2` 1.1 s.
- **Still open:** `can0` with the overlay enabled, `alive24` hog without `spi0`, the `wlan0`/`p2p0` state, plane IDs compared with dash's current values, and libmali g24p0 with Xorg.

## Risks, ordered by how much they block
1. Qt5 SerialBus missing: build it from source, or make it optional in dash.
2. MPP + kmssink on 6.1: plane IDs, X/DRM master.
3. mt76x2u 5 GHz AP: firmware package, regulatory db.
4. oFono 2.18 + distro PulseAudio: HFP/mSBC calls.
5. Suspend/resume on 6.1: the autoresume.md timings must be measured again.
6. Overlay path / config.ini format: same format as before. `can0.dtbo` on 6.1 still to confirm.
8. The image boots 7.0; setup.sh must install 6.1 and reboot before stage_dash.
7. PEP 668 for the XVF3800 tool.
