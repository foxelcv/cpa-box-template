#!/usr/bin/env bash
# Fix bot-screen clipboard (copy/paste) on Grok bot boxes.
#
# Why: x11vnc only creates its clipboard selection window after a client has
# been connected with no NEW client for 8-45s. The platform supervisor opens a
# fresh RFB health-probe connection to secondary bot desktops every ~5s, so
# that window is never created and clipboard sync silently fails.
# X11VNC_AVOID_WINDOWS=never makes x11vnc create it immediately.
#
# How: put an x11vnc wrapper first in PATH (box-x11vnc runs `x11vnc` by name;
# supervisor respawns use ~/.local/bin, the first start uses ~/bin).
#
# Usage: x11vnc-clipboard-fix.sh [--restart|--watch]
#   --restart  reconnect running x11vnc that lack the fix (viewers drop a few s)
#   --watch    stay running (single instance) and every 15s restart any x11vnc
#              that lacks the fix, e.g. a bot screen opened after the last wake
#              whose first start bypassed the wrapper (seen 2026-12-08).
# Undo:  rm ~/bin/x11vnc ~/.local/bin/x11vnc, then restart x11vnc.
set -euo pipefail
if [ "${1:-}" = "--watch" ]; then
  exec 8>/tmp/x11vnc-clipboard-fix.watch.lock
  flock -n 8 || { echo "watcher already running"; exit 0; }
  missing() { for p in $(pgrep -x x11vnc || true); do [ -r /proc/$p/environ ] || continue; tr '\0' '\n' < /proc/$p/environ 2>/dev/null | grep -qx X11VNC_AVOID_WINDOWS=never || return 0; done; [ -x "${HOME:-/home/box}/.local/bin/x11vnc" ] || return 0; return 1; }
  while :; do
    if missing; then
      echo "$(date '+%F %T %Z') watch: x11vnc without fix found"; bash "$0" --restart 8>&- || true
    fi
    sleep 15
  done
fi
H=${HOME:-/home/box}
mkdir -p "$H/bin" "$H/.local/bin"
cat > "$H/bin/x11vnc" <<'W'
#!/bin/sh
# x11vnc wrapper: create the clipboard selection window immediately
# (see cpa-box-template box/desktop/x11vnc-clipboard-fix.sh).
export X11VNC_AVOID_WINDOWS=never
exec /usr/bin/x11vnc "$@"
W
chmod 755 "$H/bin/x11vnc"
ln -sf "$H/bin/x11vnc" "$H/.local/bin/x11vnc"
echo "wrapper installed"
fixed=0; todo=0
for p in $(pgrep -x x11vnc || true); do
  disp=$(tr '\0' ' ' < /proc/$p/cmdline | grep -o -- '-display :[0-9]*' || true)
  if tr '\0' '\n' < /proc/$p/environ 2>/dev/null | grep -qx 'X11VNC_AVOID_WINDOWS=never'; then
    echo "ok   pid $p $disp"; fixed=$((fixed+1)); continue
  fi
  todo=$((todo+1))
  if [ "${1:-}" = "--restart" ]; then
    kill "$p"; echo "restart pid $p $disp"
  else
    echo "old  pid $p $disp (run with --restart to apply now)"
  fi
done
if [ "${1:-}" = "--restart" ] && [ $todo -gt 0 ]; then
  sleep 6
  for p in $(pgrep -x x11vnc || true); do
    disp=$(tr '\0' ' ' < /proc/$p/cmdline | grep -o -- '-display :[0-9]*' || true)
    tr '\0' '\n' < /proc/$p/environ | grep -qx 'X11VNC_AVOID_WINDOWS=never' && s=ok || s=MISSING
    echo "after pid $p $disp $s"
  done
fi
