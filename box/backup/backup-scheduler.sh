#!/usr/bin/env bash
# Daily CPA backup scheduler (single instance via flock). Every 5 min: once it is past BACKUP_HOUR (default 4) in LOG_TZ
# and today's backup (logs/.last-backup-date) has not run, it runs backup.sh. A box that was off at 04:00
# catches up at the next check. After a failure it waits 1 hour before retrying.
# Launched at boot by ~/boot-services.sh. Stop: touch .backup-scheduler-stopped (and kill the pid in logs/.backup-scheduler.pid).
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"
[ -f "$BOX_ENV" ] || BOX_ENV="$HOME/.config/grokbot-cpa/box.env"   # older installs
[ -f "$BOX_ENV" ] && . "$BOX_ENV"
export TZ=${LOG_TZ:-Asia/Shanghai}; mkdir -p "$D/logs"
exec 7>"$D/logs/.backup-scheduler.lock"; flock -n 7 || exit 0
echo $$ > "$D/logs/.backup-scheduler.pid"
next_try=0
while :; do
  [ -f "$D/.backup-scheduler-stopped" ] && exit 0
  today=$(date +%F); hour=$(date +%H)
  if [ "$((10#$hour))" -ge "${BACKUP_HOUR:-4}" ] && [ "$(cat "$D/logs/.last-backup-date" 2>/dev/null)" != "$today" ] \
     && [ ! -f "$D/.maintenance" ] && [ "$(date +%s)" -ge "$next_try" ]; then
    nice -n 10 /bin/bash "$D/backup.sh" >>"$D/logs/backup.log" 2>&1 7>&- || next_try=$(( $(date +%s) + 3600 ))
  fi
  sleep 300 7>&-   # keep the lock out of sleep (else a killed scheduler holds it for 5 min)
done
