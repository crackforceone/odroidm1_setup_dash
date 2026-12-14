#!/bin/sh
# Bare X server for dash: no window manager. dash runs as dash.service (DISPLAY=:0)
# and makes its own window frameless and fullscreen.
xset s off
xset s noblank
xset -dpms
setxkbmap -layout @KEYMAP@
exec sleep infinity
