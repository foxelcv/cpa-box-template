#!/usr/bin/env bash
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] && . "$BOX_ENV"   # cpa-box-template: site settings (see box/box.env.example)
# Boot hook for the box's long-running services (CPA + Cloudflare tunnel, Tailscale).
# A Grok Bot box has no systemd/cron (PID 1 is tini) and its desktop is only a window manager, so XDG autostart
# (~/.config/autostart/*.desktop) does NOT fire. The real trigger chain is:
#   bot wakes -> first agent Shell -> exec-daemon initializes it with `bash -ilc` -> ~/.profile / ~/.bashrc
#   -> cpa-box-template hook block (written by install-box.sh) -> this script.
# Optional fallback: a Grok Bot routine `@every 10m` running `bash ~/boot-services.sh`.
# After a VM swap /home/box is restored asynchronously (box copy-in); we wait for it (COPYIN_WAIT, default 900s).
# Cheap and idempotent: it only launches a supervisor whose single-instance lock is free. Supervisors are started
# with a clean environment (no agent-session secrets) and detached (setsid).
CPA_DIR=${CPA_DIR:-$HOME/cli-proxy-api}; TS_DIR=${TS_DIR:-$HOME/tailscale}; LOG=$CPA_DIR/logs/boot.log
CLEAN_ENV=(env -i HOME=$HOME USER=$(id -un) LOGNAME=$(id -un) SHELL=/bin/bash LANG=C.UTF-8
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin)
exec 9>/tmp/boot-services.lock; flock -n 9 || exit 0
free() { flock -n "$1" true 2>/dev/null; }
log() { mkdir -p "${LOG%/*}"; echo "$(TZ=${LOG_TZ:-Asia/Shanghai} date '+%F %T %Z') [$$] $*" >>"$LOG"; }
# wait until the platform finished restoring /home/box (skip if the status file is absent)
CS=/tmp/sand-copy-in-status.json
if [ -r "$CS" ]; then
  w=0; while [ $w -lt "${COPYIN_WAIT:-900}" ]; do
    ph=$(sed -nE 's/.*"phase" *: *"([a-z]+)".*/\1/p' "$CS" 2>/dev/null | head -1)
    case "$ph" in copying|pending|starting|"") sleep 5; w=$((w+5));; *) break;; esac
  done
  [ $w -gt 0 ] && log "waited ${w}s for home restore (phase=${ph:-?})"
fi
# 0. non-persistent system state: apt packages (git, gcc, gnupg, ssh...) are re-ensured on every boot
miss=""; for p in ${BOOT_APT_PKGS:-curl jq openssh-client}; do dpkg -s "$p" >/dev/null 2>&1 || dpkg -s "${p}t64" >/dev/null 2>&1 || miss="$miss $p"; done
if [ -n "$miss" ]; then log "apt missing:$miss -> installing"
  { sudo -n timeout 300 apt-get update -qq && sudo -n DEBIAN_FRONTEND=noninteractive timeout 600 apt-get install -y -qq $miss; } >>"$LOG" 2>&1 9>&- || log "apt install failed"
fi
# Swap (added 2026-11-03): the box has 16G RAM and no swap; memory pressure starved CPA into a watchdog kill loop.
# /swapfile is root-owned system state that does not survive a VM swap, so (re)create and enable it on every wake.
# Opt-out: BOOT_SWAP_SIZE=0 in box.env. Runs detached so it never delays the services below.
SWAP_FILE=${BOOT_SWAP_FILE:-/swapfile}; SWAP_SIZE=${BOOT_SWAP_SIZE:-8G}
if [ "$SWAP_SIZE" != 0 ] && ! grep -q "^$SWAP_FILE " /proc/swaps 2>/dev/null && sudo -n true 2>/dev/null; then
  "${CLEAN_ENV[@]}" SWAP_FILE="$SWAP_FILE" SWAP_SIZE="$SWAP_SIZE" LOG="$LOG" setsid -f /bin/bash -c '
    ts() { TZ=Asia/Shanghai date "+%F %T %Z"; }
    { [ -f "$SWAP_FILE" ] || sudo -n fallocate -l "$SWAP_SIZE" "$SWAP_FILE"; } &&
    sudo -n chmod 600 "$SWAP_FILE" && { sudo -n swapon "$SWAP_FILE" 2>/dev/null || { sudo -n mkswap "$SWAP_FILE" >/dev/null && sudo -n swapon "$SWAP_FILE"; }; } &&
      echo "$(ts) swap $SWAP_FILE ($SWAP_SIZE) enabled" >>"$LOG" || echo "$(ts) swap $SWAP_FILE setup FAILED" >>"$LOG"' </dev/null >/dev/null 2>&1 9>&-
fi
if [ -d "$CPA_DIR" ] && [ ! -f "$CPA_DIR/.watchdog-stopped" ] && free "$CPA_DIR/.watchdog.lock"; then
  # after a reset apt packages or the binary may be missing -> bootstrap installs them (it does not start anything here)
  need=""; for c in curl jq flock pgrep ss; do command -v "$c" >/dev/null || need="$need $c"; done
  [ -x "$CPA_DIR/bin/cli-proxy-api" ] || need="$need cli-proxy-api"
  if [ -n "$need" ] && [ -x ${CPA_BOOTSTRAP:-$HOME/cpa-bootstrap.sh} ]; then
    log "missing:$need -> cpa-bootstrap.sh"; BOOT_SERVICES_CHILD=1 ${CPA_BOOTSTRAP:-$HOME/cpa-bootstrap.sh} >>"$LOG" 2>&1 9>&-
  fi
  log "uptime $(cut -d. -f1 /proc/uptime)s: starting CPA watchdog"
  "${CLEAN_ENV[@]}" setsid -f /bin/bash "$CPA_DIR/watchdog.sh" >>"$CPA_DIR/logs/watchdog.log" 2>&1 </dev/null 9>&-
fi
# Daily encrypted CPA backup to Cloudflare R2 (04:00 SGT, catch-up if missed). Opt-out: touch $CPA_DIR/.backup-scheduler-stopped
if [ -x "$CPA_DIR/backup-scheduler.sh" ] && [ ! -f "$CPA_DIR/.backup-scheduler-stopped" ] && free "$CPA_DIR/logs/.backup-scheduler.lock"; then
  "${CLEAN_ENV[@]}" setsid -f /bin/bash "$CPA_DIR/backup-scheduler.sh" >/dev/null 2>&1 </dev/null 9>&-; log "backup scheduler launched"
fi
if [ -x "$TS_DIR/ensure-up.sh" ] && [ ! -f "$TS_DIR/.watchdog-stopped" ] && free "$TS_DIR/.watchdog.lock"; then
  log "uptime $(cut -d. -f1 /proc/uptime)s: starting Tailscale (ensure-up + watchdog)"
  "${CLEAN_ENV[@]}" setsid -f /bin/bash "$TS_DIR/ensure-up.sh" >/dev/null 2>&1 </dev/null 9>&-
fi
# >>> box-maint >>> (2026-12-11) heartbeat + swap log + cache redirect + daily janitor: ~/cpa-box-bin/box-maint.sh
BM="${PERSIST_ROOT:-$HOME}/cpa-box-bin/box-maint.sh"; BML="${CPA_DIR:-$HOME/cli-proxy-api}/logs/.box-maint.lock"
if [ -x "$BM" ] && [ "${BOX_MAINT:-1}" != 0 ] && mkdir -p "${BML%/*}" && flock -n "$BML" true 2>/dev/null; then
  env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" SHELL=/bin/bash LANG=C.UTF-8 \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin setsid -f /bin/bash "$BM" >/dev/null 2>&1 </dev/null 9>&-
fi
# <<< box-maint <<<
# Bot-screen clipboard fix (added 2026-12-06): the platform's ~5s RFB health probe keeps x11vnc from ever creating its
# clipboard window on secondary bot desktops; an x11vnc wrapper in ~/bin + ~/.local/bin sets X11VNC_AVOID_WINDOWS=never.
# Re-ensured on every wake, then a --watch loop (single instance) restarts any x11vnc that lacks it within ~15s. Opt-out: BOX_X11VNC_CLIPBOARD_FIX=0 in box.env.
CBFIX="${PERSIST_ROOT:-$HOME}/cpa-box-bin/x11vnc-clipboard-fix.sh"
if [ "${BOX_X11VNC_CLIPBOARD_FIX:-1}" != 0 ] && [ -x "$CBFIX" ]; then
  "${CLEAN_ENV[@]}" setsid -f /bin/bash "$CBFIX" --restart >>"$LOG" 2>&1 </dev/null 9>&-
  "${CLEAN_ENV[@]}" setsid -f /bin/bash "$CBFIX" --watch >>"$LOG" 2>&1 </dev/null 9>&-
fi
exit 0
