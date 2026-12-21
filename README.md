# odroidm1_setup_dash

Sets up an Odroid M1 (Hardkernel Ubuntu 26.04 server image) as a dash / wireless Android Auto head unit.
The Ubuntu 20.04 version is the tag `ubuntu-20.04`. Port notes and first-boot findings: [ubuntu26.04.md](ubuntu26.04.md), checks: `sudo ./first-boot-check.sh`.

## Use

```bash
git clone https://github.com/crackforceone/odroidm1_setup_dash && cd odroidm1_setup_dash
cp setup.conf.example setup.conf && nano setup.conf      # Wi-Fi password, user, country
sudo ./setup.sh system      # then: sudo reboot
./setup.sh dash             # as the dash user (long: builds aasdk, openauto, dash); then: sudo reboot
./setup.sh check            # read-only, lists what is missing
```

Afterwards, by hand: pair the phone once through dash, and check camera devices and the vehicle plugin in dash's settings.
Commit and push the dash and openauto repos before setting up a new system: install.sh builds what is on GitHub.

## What it sets up

| Stage | What |
|---|---|
| system | Automatic apt updates off; `apt-get upgrade`; packages (X11 without a window manager, ofono, iw, can-utils, gpiod, systemd-coredump, Rockchip MPP/RGA + `gstreamer1.0-rockchip1` from Hardkernel's repo…); vendor kernel 6.1 (`linux-image-odroidm1`, selected with `flash-kernel --force`, because the image boots a mainline kernel without MPP and on-board CAN); overlay `alive24` (PIN 24 held high, `boot/alive24.dts`) and `boot/config.ini`; fixed `regulatory.db` (`firmware/`, diverted so wireless-regdb updates can't replace it); hostname; groups; everything in `rootfs/` (dash.service, can-setup.service + can0-up + resume hook, can0 unmanaged by networkd, auto-login, logind power key → suspend, udev rules incl. removing the vendor kernel's `p2p0`, `hantro_vpu` blacklist, NetworkManager settings, polkit rule and sudoers rule for the fast resume). The hotspot is created later, in the dash stage |
| dash | removes the image's mainline kernel; dash clone; Qt5 SerialBus from `debs/` (not packaged on 26.04, see ubuntu26.04.md); `install.sh --deps`; `install.sh --ofono --aasdk --openauto --dash` (distro PulseAudio 17 and GStreamer 1.28 with kmssink); files in `home/` (`.bash_profile` → `startx`, `.xinitrc` with no window manager, PulseAudio `default.pa`, audio keeper `dash-audio.sh` + user service, dash settings, `openauto.ini`); XVF3800 control tool (in a venv); hotspot connection (needs the vendor kernel from the system stage running) |
| check | Read-only check of all of the above |

Files in `rootfs/` and `home/` are templates: `@USER@`, `@HOME@`, `@UID@`, `@COUNTRY@`, `@KEYMAP@`, `@WIFI_SSID@`, `@WIFI_PSK@` are filled in from `setup.conf`. Existing files that differ are kept as `*.bak-setup`.
`dash.conf` and `openauto.ini` are only written when missing.

## Hardware assumptions

- eth0 MAC: `ETH_MAC` in `setup.conf` (the board's original `00:1e:06:…`), or one derived from the SoC serial. Petitboot, which used to pass the MAC from the SPI flash, is skipped (`skip_spiboot=true`), so setup puts `setenv ethaddr` into boot.scr (`/etc/flash-kernel/ubootenv.d/upstream/50-dash-ethaddr`) and U-Boot writes it into the device tree, as in the Yocto build. A system-sleep hook restarts eth0 after every resume: the driver's resume alone leaves it without DHCPv4.

- Wi-Fi dongle with 5 GHz AP mode (MT7612U / mt76x2u). Hotspot: channel `WIFI_CHANNEL` (149 by default), WPA2, PMF off, no MAC binding.
- Optional M.2 Wi-Fi cards instead, via `WIFI_DRIVERS` in `setup.conf`: `iwlwifi-lar` (Intel, e.g. 8265; channel 149 and up only) and `mt7922` (MediaTek MT7922/MT7921). Their drivers are debs in `debs/` built for the vendor kernel by `tools/build-iwlwifi.sh` and `tools/build-mt7922.sh`; rebuild them after a kernel update.
- Audio: reSpeaker XVF3800 (mic + echo reference) and an Apple USB-C jack adapter (speakers). `dash-audio.sh` finds both by name (`MIC_MATCH`, `SPK_MATCH`); set the names at the top of the script to override.
- CAN: internal can0 (overlay `can0`), 100 kbit/s, CAN FD data 500 kbit/s (`CAN_BITRATE`, `CAN_DBITRATE` in `setup.conf`). Set up by `/usr/local/sbin/can0-up`, run by `can-setup.service` whenever can0 appears and by a system-sleep hook after every resume; it also sets `restart-ms` so can0 recovers from bus-off by itself. systemd-networkd leaves can0 alone (`80-can.network`: `Unmanaged=yes`), because its CAN settings fail on the vendor kernel and it took can0 down at resume.
