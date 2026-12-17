#!/bin/bash
# dash audio chain keeper (run by ~/.config/systemd/user/dash-audio.service)
#
#                 ┌──> Apple USB-C jack (48 kHz) ──> amp/speakers      (what you hear)
#   dash_out ─────┤
#  (combine-sink) └──> XVF3800 USB output (16 kHz, jack unused)         (AEC reference for the XVF3800)
#
#   XVF3800 USB capture, channel 0 ("conference": on-chip AEC + NS + AGC) ──> dash_mic (remap-source)
#
# The XVF3800 does echo cancellation, noise suppression and gain control on its own. It can only
# cancel what it receives on its USB playback endpoint, so everything played on the speakers is
# also sent to it (combine-sink keeps both outputs in time with each other).
# dash_out = default sink, dash_mic = default source (dash, and Bluetooth HFP calls via
# module-bluetooth-policy loopbacks, use the defaults).
#
# Quirk: the XVF3800 delivers no capture data while its playback endpoint is idle, so a silent
# stream is kept playing into it (keepalive) even when nothing else plays.
#
# PulseAudio does not rebuild combine/remap modules when USB devices disappear and come back
# (suspend/resume, replug). This script does it:
#   - at login,
#   - whenever PulseAudio reports a card/sink/source being added or removed,
#   - after every resume (logind PrepareForSleep=false).
# Everything it does is idempotent. PulseAudio is restarted only as a last resort.
#
# Frozen PulseAudio: when the USB hubs lose power while audio plays (ignition off; on the test
# bench the hubs are switched off by hand), PulseAudio can hang ("q overrun, queuing locally",
# ignores SIGTERM). Every client call then blocks, including openauto closing its audio streams,
# which keeps Android Auto from reconnecting until PulseAudio is gone. So every pactl call here
# has a timeout, and freeze_watch kills and restarts a PulseAudio that stops answering. Right
# after a power cut is also the safe moment for that: the Bluetooth dongle lost power too, so no
# phone is connected (PulseAudio 17.0 can abort when it starts while a phone is connected).
#
# Phone side: the phone runs its own echo cancelling / noise reduction (HFP "NREC") on the call
# mic signal unless the hands-free unit switches it off. Cleaning an already cleaned signal again
# degrades the voice, so it is switched off on every phone connection (phone_nrec_off). The phone
# turns it back on by itself at every new Bluetooth connection; HFP has no command to re-enable it.
#
# ---- HARDWARE NAMES: the only place they appear. Edit here after a hardware swap. ----
MIC=
MIC_OUT=
MIC_CHANNEL=front-left   # USB 2ch firmware: channel 0 (front-left) = conference output, 1 = ASR output
SPK=
MIC_ALSA_ID=             # card ids in /proc/asound/cards, used for the last-resort check
SPK_ALSA_ID=
# Any name above left empty is detected automatically: the first device whose name matches
# these patterns (regex; matched against PulseAudio names and /proc/asound/cards descriptions).
MIC_MATCH='XVF3800'
SPK_MATCH='USB-C.to.3\.5mm'
# ----------------------------------------------------------------------------------------

export XDG_RUNTIME_DIR=/run/user/$(id -u)
LOG=$HOME/.config/pulse/dash-audio.log
LOCK=$XDG_RUNTIME_DIR/dash-audio.lock

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# All pactl calls time out instead of hanging on a frozen PulseAudio (see above).
PACTL=$(command -v pactl)
# Failed changes (not queries) are logged with their arguments.
pactl() {
    local rc=0
    timeout 5 "$PACTL" "$@" || rc=$?
    case "$rc:$1" in 0:*|*:stat|*:list|*:info) ;; *) log "pactl $* failed (rc $rc)";; esac
    return $rc
}

# Keep the log small
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -gt 200000 ] && tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"

idx_of() { pactl list short "$1" 2>/dev/null | awk -v n="$2" '$2==n {print $1; exit}'; }

# Fill in empty HARDWARE NAMES (see above). Names set by hand are never changed.
first_pa() { pactl list short "$1" 2>/dev/null | awk -v pre="$2" -v p="$3" 'index($2, pre)==1 && $2 !~ /\.monitor$/ && $2 ~ p {print $2; exit}'; }
alsa_id() { awk -v p="$1" '/^ *[0-9]+ \[/ && $0 ~ p {s=$0; sub(/^[^[]*\[/, "", s); sub(/ *\].*/, "", s); print s; exit}' /proc/asound/cards 2>/dev/null; }
detect_hw() {
    local found=""
    [ -n "$MIC" ]         || { MIC=$(first_pa sources alsa_input. "$MIC_MATCH");   [ -n "$MIC" ] && found+=" MIC=$MIC"; }
    [ -n "$MIC_OUT" ]     || { MIC_OUT=$(first_pa sinks alsa_output. "$MIC_MATCH"); [ -n "$MIC_OUT" ] && found+=" MIC_OUT=$MIC_OUT"; }
    [ -n "$SPK" ]         || { SPK=$(first_pa sinks alsa_output. "$SPK_MATCH");     [ -n "$SPK" ] && found+=" SPK=$SPK"; }
    [ -n "$MIC_ALSA_ID" ] || { MIC_ALSA_ID=$(alsa_id "$MIC_MATCH"); [ -n "$MIC_ALSA_ID" ] && found+=" MIC_ALSA_ID=$MIC_ALSA_ID"; }
    [ -n "$SPK_ALSA_ID" ] || { SPK_ALSA_ID=$(alsa_id "$SPK_MATCH"); [ -n "$SPK_ALSA_ID" ] && found+=" SPK_ALSA_ID=$SPK_ALSA_ID"; }
    # Runs in subshells too (locked, watchers): log each detection result only once.
    [ -z "$found" ] || tail -n 200 "$LOG" 2>/dev/null | grep -qF "detected:$found" || log "detected:$found"
}
module_of() { pactl list short modules | awk -v m="$1" -v pat="$2" '$2==m && index($0, pat) {print $1}'; }

# Silent stream into the XVF3800's output so its capture keeps running.
# sink_dont_move=true: if the device disappears the loopback unloads itself instead of being
# rescued onto the speakers; it is re-created on the next ensure.
keepalive() {
    [ -n "$(module_of module-loopback source=xvf_keepalive)" ] && return 0
    [ -n "$(idx_of sources xvf_keepalive)" ] ||
        pactl load-module module-null-source source_name=xvf_keepalive rate=16000 channels=2 >/dev/null
    if pactl load-module module-loopback source=xvf_keepalive sink="$MIC_OUT" \
            source_dont_move=true sink_dont_move=true latency_msec=100 >/dev/null; then
        log "keepalive stream to XVF3800 output started"
    else
        log "ERROR: keepalive loopback failed"; return 1
    fi
}

ensure_out() {
    local spk_ok ref_ok
    spk_ok=$(idx_of sinks "$SPK"); ref_ok=$(idx_of sinks "$MIC_OUT")
    if [ -n "$(idx_of sinks dash_out)" ]; then
        # combine-sink does not reliably re-attach a slave that came back: rebuild it instead.
        if [ -z "$spk_ok" ] || [ -z "$ref_ok" ]; then
            log "an output of dash_out disappeared -> unloading it (streams are rescued, moved back later)"
            module_of module-combine-sink sink_name=dash_out | xargs -r -n1 timeout 5 "$PACTL" unload-module
        fi
    fi
    [ -n "$spk_ok" ] || { log "waiting: speaker not in PulseAudio"; return 1; }
    [ -n "$ref_ok" ] || { log "waiting: XVF3800 output not in PulseAudio"; return 1; }
    [ -n "$(idx_of sinks dash_out)" ] && return 0
    if pactl load-module module-combine-sink sink_name=dash_out slaves="$SPK,$MIC_OUT" \
            rate=48000 channels=2 sink_properties=device.description=dash_out >/dev/null 2>>"$LOG"; then
        log "dash_out loaded (Apple + XVF3800 reference)"
    else
        log "ERROR: dash_out load failed"; return 1
    fi
}

ensure_mic() {
    [ -n "$(idx_of sources dash_mic)" ] && return 0   # remap-source unloads itself if the mic goes away
    [ -n "$(idx_of sources "$MIC")" ] || { log "waiting: mic not in PulseAudio"; return 1; }
    if pactl load-module module-remap-source source_name=dash_mic master="$MIC" \
            channels=1 master_channel_map="$MIC_CHANNEL" channel_map=mono \
            source_properties=device.description=dash_mic >/dev/null 2>>"$LOG"; then
        log "dash_mic loaded (XVF3800 $MIC_CHANNEL)"
    else
        log "ERROR: dash_mic load failed"; return 1
    fi
}

move_streams() {
    local hw_sinks hw_sources
    # Also called on its own (new streams), outside ensure: names detected there were set in a
    # locked subshell and are gone. Without MIC_OUT the keepalive loopback would count as a
    # stream to move (it can't be moved: sink_dont_move).
    detect_hw
    # Streams that sit directly on any ALSA device -> move onto dash_out / dash_mic. Catches streams
    # opened before dash_* existed and streams module-rescue-streams parked elsewhere.
    # Left alone: the XVF3800 output (keepalive + dash_out's own reference stream), the modules'
    # own internal streams, and Bluetooth (bluez_*) streams.
    if [ -n "$(idx_of sinks dash_out)" ]; then
        hw_sinks=$(pactl list short sinks | awk -v x="$MIC_OUT" '$2 ~ /^alsa_output\./ && $2 != x {printf "%s,", $1}')
        pactl list short sink-inputs | awk -v hw=",$hw_sinks" '$4!="module-combine-sink.c" && index(hw, ","$2",") {print $1}' |
            while read -r i; do pactl move-sink-input "$i" dash_out && log "moved sink-input $i -> dash_out"; done
    fi
    if [ -n "$(idx_of sources dash_mic)" ]; then
        hw_sources=$(pactl list short sources | awk '$2 ~ /^alsa_input\./ {printf "%s,", $1}')
        pactl list short source-outputs | awk -v hw=",$hw_sources" '$4!="module-remap-source.c" && index(hw, ","$2",") {print $1}' |
            while read -r i; do pactl move-source-output "$i" dash_mic && log "moved source-output $i -> dash_mic"; done
    fi
    # dash's RtAudio streams have come back muted (raw volume 100 ≈ 0%) via module-stream-restore before.
    pactl list sink-inputs | awk '/^Sink Input #/ {sub("#","",$3); i=$3} /application.name = "RtAudio"/ {print i}' |
        while read -r i; do pactl set-sink-input-volume "$i" 100%; done
}

ensure() {
    pactl stat >/dev/null 2>&1 || return 1
    detect_hw
    # Migration from the old setup: PulseAudio's own echo canceller is no longer used.
    module_of module-echo-cancel sink_name=ec_ref | xargs -r -n1 timeout 5 "$PACTL" unload-module
    local ok=0
    if [ -n "$(idx_of sinks "$MIC_OUT")" ]; then keepalive || ok=1; fi
    ensure_out || ok=1
    ensure_mic || ok=1
    [ -n "$(idx_of sinks dash_out)" ] && pactl set-default-sink dash_out
    [ -n "$(idx_of sources dash_mic)" ] && pactl set-default-source dash_mic
    # Full level everywhere: the XVF3800 needs a full-scale reference; the phone controls volume.
    for s in "$SPK" "$MIC_OUT" dash_out; do pactl set-sink-volume "$s" 100% 2>/dev/null; pactl set-sink-mute "$s" 0 2>/dev/null; done
    for s in "$MIC" dash_mic; do pactl set-source-volume "$s" 100% 2>/dev/null; pactl set-source-mute "$s" 0 2>/dev/null; done
    move_streams
    phone_nrec_off
    return $ok
}

# Switch off the phone's own echo cancelling / noise reduction (HFP AT+NREC=0) via oFono.
# Returns 1 while a connected phone has no Handsfree interface yet (connection still coming up).
phone_nrec_off() {
    local m props rc=0
    for m in $(dbus-send --system --print-reply --dest=org.ofono / org.ofono.Manager.GetModems 2>/dev/null |
               awk '/object path "\/hfp\// {gsub(/"/, "", $3); print $3}'); do
        props=$(dbus-send --system --print-reply --dest=org.ofono "$m" org.ofono.Handsfree.GetProperties 2>/dev/null) || { rc=1; continue; }
        echo "$props" | grep -q '"echo-canceling-and-noise-reduction"' || continue   # phone can't switch it off
        echo "$props" | grep -A1 '"EchoCancelingNoiseReduction"' | grep -q 'boolean true' || continue   # already off
        if dbus-send --system --print-reply --dest=org.ofono "$m" org.ofono.Handsfree.SetProperty \
                string:EchoCancelingNoiseReduction variant:boolean:false >/dev/null 2>>"$LOG"; then
            log "phone echo cancelling/noise reduction switched off (${m##*/})"
        else
            log "ERROR: could not switch off phone echo cancelling/noise reduction (${m##*/})"; rc=1
        fi
    done
    return $rc
}

# ---- Phone watcher (background): act as soon as oFono reports a new or changed phone connection ----
phone_watch() {
    dbus-monitor --system "type='signal',sender='org.ofono',interface='org.ofono.Manager',member='ModemAdded'" \
                          "type='signal',sender='org.ofono',interface='org.ofono.Modem',member='PropertyChanged'" 2>/dev/null |
    while read -r line; do
        case "$line" in
            signal*)
                while read -r -t 2 _; do :; done   # collect the burst of signals
                for _ in 1 2 3 4 5; do phone_nrec_off && break; sleep 2; done ;;
        esac
    done
}

locked() { ( flock 9; "$@" ) 9>"$LOCK"; }

# Retry ensure for up to $1 seconds (USB devices can take a moment to appear)
ensure_retry() {
    local t=$1
    for _ in $(seq 1 "$t"); do locked ensure && return 0; sleep 1; done
    log "ERROR: audio chain not complete after ${t}s"
    return 1
}

# ---- Freeze watcher (background) ----
# True if PulseAudio runs but does not answer: two status requests in a row time out.
# (Not running at all is not a freeze: pactl then fails at once with "Connection refused".)
pa_frozen() {
    local _
    for _ in 1 2; do
        timeout 3 "$PACTL" stat >/dev/null 2>&1
        [ $? -eq 124 ] || return 1
    done
    return 0
}

pa_kill_restart() {
    log "PulseAudio frozen ($1) -> killing and restarting it"
    systemctl --user kill --signal=SIGKILL pulseaudio.service
    sleep 1
    # pulseaudio.service restarts itself after the kill (Restart=on-failure); start is the backup.
    systemctl --user start pulseaudio.service
}

# Checks every second for 20 s after a sound card appears or disappears (that's when PulseAudio
# freezes), otherwise every 10 s.
freeze_watch() {
    local cards prev="" fast=0 tick=0
    while true; do
        cards=$(cat /proc/asound/cards 2>/dev/null)
        [ "$cards" != "$prev" ] && { prev=$cards; fast=20; }
        tick=$((tick + 1))
        if [ $fast -gt 0 ] || [ $((tick % 10)) -eq 0 ]; then
            [ $fast -gt 0 ] && fast=$((fast - 1))
            if pa_frozen; then
                pa_kill_restart "no answer for 6 s"
                fast=0; prev=$(cat /proc/asound/cards 2>/dev/null)
                sleep 10
            fi
        fi
        sleep 1
    done
}

# ---- Resume watcher (background) ----
resume_watch() {
    dbus-monitor --system "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'" 2>/dev/null |
    while read -r line; do
        case "$line" in
            *"boolean false"*)
                log "resume detected"
                sleep 2
                ensure_retry 10 && { log "resume: audio chain OK"; continue; }
                # Last resort: the devices exist in ALSA but PulseAudio did not pick them up.
                detect_hw
                if grep -q "\[$MIC_ALSA_ID *\]" /proc/asound/cards && grep -q "\[$SPK_ALSA_ID *\]" /proc/asound/cards; then
                    log "resume: devices present in ALSA but not usable in PulseAudio -> restarting PulseAudio"
                    systemctl --user restart pulseaudio.service
                fi
                ;;
        esac
    done
}

log "dash-audio started (pid $$)"
resume_watch &
phone_watch &
freeze_watch &
trap 'kill 0' EXIT

# ---- Main loop: follow PulseAudio events; restart if PulseAudio restarts ----
while true; do
    until pactl stat >/dev/null 2>&1; do sleep 1; done
    ensure_retry 30
    "$PACTL" subscribe 2>/dev/null | while read -r line; do
        case "$line" in
            *"'new' on card"*|*"'remove' on card"*|*"'new' on sink #"*|*"'remove' on sink #"*|*"'new' on source #"*|*"'remove' on source #"*)
                # Collect the burst of events, then act once
                while read -r -t 2 _; do :; done
                ensure_retry 10 ;;
            *"'new' on sink-input"*|*"'new' on source-output"*)
                sleep 0.3
                locked move_streams ;;
        esac
    done
    log "lost connection to PulseAudio, waiting"
    sleep 2
done
