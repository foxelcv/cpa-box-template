#!/usr/bin/env bash
# Box maintenance loop (single instance via flock; launched by ~/boot-services.sh on every wake, no bot needed):
#  - at start: point tool caches at /var/tmp/box-cache (box-janitor.py redirect) and append this boot to
#    ~/.box-swap-log.jsonl (box-janitor.py swaplog: copy-in status, boot stages, downtime since last heartbeat, sizes)
#  - every 60s: write ~/.box-heartbeat (epoch seconds); a wall-clock jump > PAUSE_GAP s is logged as a VM pause
#  - daily after JANITOR_HOUR (LOG_TZ, default 05): box-janitor.py clean (real run; a box that was off catches up)
# Logs: <CPA logs>/janitor.log, janitor.jsonl, janitor-last.json. Opt-out: BOX_MAINT=0 in box.env (whole loop) or
# BOX_JANITOR=0 (no cleaning, heartbeat + swap log stay). Stop now: touch ~/cli-proxy-api/.box-maint-stopped.
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] || BOX_ENV="$HOME/.config/grokbot-cpa/box.env"
[ -f "$BOX_ENV" ] && . "$BOX_ENV"
[ "${BOX_MAINT:-1}" = 0 ] && exit 0
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; J="$D/box-janitor.py"
CPA_DIR=${CPA_DIR:-$HOME/cli-proxy-api}; LOG_DIR=$CPA_DIR/logs; [ -d "$CPA_DIR" ] || LOG_DIR=$HOME/.box-janitor
export TZ=${LOG_TZ:-Asia/Shanghai} CPA_DIR LOG_TZ=${LOG_TZ:-Asia/Shanghai}; mkdir -p "$LOG_DIR"
exec 7>"$LOG_DIR/.box-maint.lock"; flock -n 7 || exit 0
echo $$ > "$LOG_DIR/.box-maint.pid"
log() { echo "$(date '+%F %T %Z') [maint $$] $*" >>"$LOG_DIR/janitor.log"; }
HB=$HOME/.box-heartbeat; PAUSE_GAP=${PAUSE_GAP:-150}
# wait for the platform's home restore (boot-services.sh normally did already)
CS=/tmp/sand-copy-in-status.json; w=0
while [ -r "$CS" ] && [ $w -lt 900 ]; do
  case "$(sed -nE 's/.*"phase" *: *"([a-z]+)".*/\1/p' "$CS" 2>/dev/null | head -1)" in copying|pending|starting|"") sleep 5; w=$((w+5));; *) break;; esac
done
log "started (uptime $(cut -d. -f1 /proc/uptime)s)"
nice -n 10 python3 "$J" redirect >>"$LOG_DIR/janitor.log" 2>&1 7>&-
nice -n 10 python3 "$J" swaplog >>"$LOG_DIR/janitor.log" 2>&1 7>&-
last=$(date +%s)
while :; do
  [ -f "$CPA_DIR/.box-maint-stopped" ] && { log "stopped (.box-maint-stopped)"; exit 0; }
  now=$(date +%s)
  [ $((now - last)) -gt "$PAUSE_GAP" ] && python3 "$J" pause "$last" "$now" >>"$LOG_DIR/janitor.log" 2>&1 7>&-
  last=$now; echo "$now" > "$HB.tmp" && mv -f "$HB.tmp" "$HB"
  [ "$(stat -c %s "$LOG_DIR/janitor.log" 2>/dev/null || echo 0)" -gt 5242880 ] && mv -f "$LOG_DIR/janitor.log" "$LOG_DIR/janitor.log.1"
  if [ "${BOX_JANITOR:-1}" != 0 ] && [ "$((10#$(date +%H)))" -ge "${JANITOR_HOUR:-5}" ] && [ "$(cut -d. -f1 /proc/uptime)" -gt 600 ] \
     && [ "$(cat "$LOG_DIR/.last-janitor-date" 2>/dev/null)" != "$(date +%F)" ] && [ ! -f "$CPA_DIR/.maintenance" ]; then
    date +%F > "$LOG_DIR/.last-janitor-date"; log "daily clean"
    nice -n 15 ionice -c3 python3 "$J" clean --quiet >>"$LOG_DIR/janitor.log" 2>&1 7>&- || log "clean failed rc=$?"
  fi
  sleep 60 7>&-
done
