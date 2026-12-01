#!/usr/bin/env bash
# Stop the cpa-box scheme and remove its boot hook. Dry run unless --yes.
#   uninstall.sh [--yes] [--purge]   --purge also deletes $CPA_DIR (config, secrets, auths!) and $TS_DIR (tailscale state)
set -uo pipefail
YES=0; PURGE=0
for a in "$@"; do case "$a" in --yes|-y) YES=1;; --purge) PURGE=1;; *) sed -n '2,3p' "$0"; exit 2;; esac; done
CFG="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"
# shellcheck disable=SC1090
[ -f "$CFG" ] && . "$CFG"
CPA_DIR=${CPA_DIR:-$HOME/cli-proxy-api}; TS_DIR=${TS_DIR:-$HOME/tailscale}
echo "will stop the CPA watchdog/tunnel/CPA, the backup scheduler and the Tailscale watchdog, and remove the boot hook from ~/.profile ~/.bashrc"
[ $PURGE = 1 ] && echo "will DELETE $CPA_DIR and $TS_DIR (including secrets, auths, tailscale state)"
[ $YES = 1 ] || { echo "dry run; re-run with --yes"; exit 0; }
[ -x "$CPA_DIR/stop-all.sh" ] && "$CPA_DIR/stop-all.sh"
touch "$CPA_DIR/.backup-scheduler-stopped" 2>/dev/null
p=$(cat "$CPA_DIR/logs/.backup-scheduler.pid" 2>/dev/null) && grep -q backup-scheduler "/proc/$p/cmdline" 2>/dev/null && kill "$p"
touch "$TS_DIR/.watchdog-stopped" 2>/dev/null
p=$(cat "$TS_DIR/watchdog.pid" 2>/dev/null) && grep -q "$TS_DIR/watchdog" "/proc/$p/cmdline" 2>/dev/null && kill "$p"
for f in "$HOME/.profile" "$HOME/.bashrc"; do
  [ -f "$f" ] && grep -q '# >>> cpa-box boot hook >>>' "$f" && { cp -p "$f" "$f.bak-uninstall"; sed -i '/# >>> cpa-box boot hook >>>/,/# <<< cpa-box boot hook <<</d' "$f"; echo "hook removed: $f"; }
done
if [ $PURGE = 1 ]; then
  sudo -n "$TS_DIR/tailscale" --socket="$TS_DIR/tailscaled.sock" down 2>/dev/null
  p=$(cat "$TS_DIR/tailscaled.pid" 2>/dev/null) && sudo -n kill "$p" 2>/dev/null
  rm -rf "$CPA_DIR" "$HOME/boot-services.sh" "$HOME/cpa-bootstrap.sh" "${PERSIST_ROOT:-$HOME}/cpa-box-bin"; sudo -n rm -rf "$TS_DIR"
fi
echo "uninstall finished"
