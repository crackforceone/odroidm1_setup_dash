# If running from tty1 start X (see ~/.xinitrc)
if [ -z "$DISPLAY" ] && [ "$XDG_VTNR" = 1 ]; then
  exec startx
fi
