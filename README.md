# odroidm1_setup_dash

Sets up an Odroid M1 (Hardkernel Ubuntu 20.04 server image) as a dash / wireless Android Auto head unit.

## Use

```bash
git clone https://github.com/crackforceone/odroidm1_setup_dash && cd odroidm1_setup_dash
cp setup.conf.example setup.conf && nano setup.conf      # Wi-Fi password, user, country
sudo ./setup.sh system      # then: sudo reboot
./setup.sh dash             # as the dash user (long: builds PulseAudio 17, aasdk, openauto, dash); then: sudo reboot
./setup.sh check            # read-only, lists what is missing
```

Afterwards, by hand: pair the phone once through dash, and check camera devices and the vehicle plugin in dash's settings.
Commit and push the dash and openauto repos before setting up a new system: install.sh builds what is on GitHub.

## What it sets up

| Stage | What |
|---|---|
| system | Packages (X11 without a window manager, ofono, iw, can-utils, gpiod, systemd-coredump…); kernel 5.10.198 (`debs/`); overlay `alive24` (PIN 24 held high, `boot/alive24.dts`) and `boot/config.ini`; fixed `regulatory.db` (`firmware/`, diverted so wireless-regdb updates can't replace it); hostname; groups; everything in `rootfs/` (dash.service, can-setup.service + can0 networkd config, auto-login, logind power key → suspend, udev rules, NetworkManager settings, polkit rule and sudoers rule for the fast resume). The hotspot is created later, in the dash stage |
| dash | dash clone; `install.sh --deps`; GStreamer 1.22.12 with kmssink + Rockchip MPP plugin (`debs/`, the replaced distro packages are held); `install.sh --pulseaudio --ofono --aasdk --openauto --dash`; files in `home/` (`.bash_profile` → `startx`, `.xinitrc` with no window manager, PulseAudio `default.pa`, audio keeper `dash-audio.sh` + user service, dash settings, `openauto.ini`); XVF3800 control tool; hotspot connection (needs the 5.10 kernel from the system stage running, for the Wi-Fi dongle) |
| check | Read-only check of all of the above |

Files in `rootfs/` and `home/` are templates: `@USER@`, `@HOME@`, `@UID@`, `@COUNTRY@`, `@KEYMAP@`, `@WIFI_SSID@`, `@WIFI_PSK@` are filled in from `setup.conf`. Existing files that differ are kept as `*.bak-setup`.
`dash.conf` and `openauto.ini` are only written when missing.

## Hardware assumptions

- Wi-Fi dongle with 5 GHz AP mode (MT7612U / mt76x2u). Hotspot: channel 36, WPA2, PMF off, no MAC binding.
- Audio: reSpeaker XVF3800 (mic + echo reference) and an Apple USB-C jack adapter (speakers). `dash-audio.sh` finds both by name (`MIC_MATCH`, `SPK_MATCH`); set the names at the top of the script to override.
- CAN: internal can0 (overlay `can0`), 100 kbit/s, CAN FD data 500 kbit/s.
