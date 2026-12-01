#!/usr/bin/env bash
# Build the CPA management panel (single-file HTML) from the panel fork and install it as static/management.html.
#   build-panel.sh            PANEL_REPO / PANEL_REF from box.env (default foxelcv fork, dev)
# Installs bun into ~/.bun if missing (bun.sh installer). config.yaml keeps disable-auto-update-panel: true so CPA
# never replaces this build with an upstream release.
set -euo pipefail
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] && . "$BOX_ENV"
CPA_DIR=${CPA_DIR:-$HOME/cli-proxy-api}
PANEL_REPO=${PANEL_REPO:-https://github.com/foxelcv/Cli-Proxy-API-Management-Center.git}
PANEL_REF=${PANEL_REF:-dev}
SRC=${PANEL_SRC_DIR:-$HOME/build/panel}
command -v git >/dev/null && command -v unzip >/dev/null || sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git unzip >/dev/null
export PATH="$HOME/.bun/bin:$PATH"
if ! command -v bun >/dev/null; then curl -fsSL https://bun.sh/install | bash >/dev/null; fi
mkdir -p "$(dirname "$SRC")"
[ -d "$SRC/.git" ] || git clone -q "$PANEL_REPO" "$SRC"
git -C "$SRC" fetch -q origin "$PANEL_REF" && git -C "$SRC" checkout -q --detach FETCH_HEAD
git -C "$SRC" fetch -q --tags origin 2>/dev/null || true
ver=$(git -C "$SRC" describe --tags --always 2>/dev/null)
cd "$SRC"
bun install --frozen-lockfile >/dev/null 2>&1 || bun install >/dev/null
VERSION="$ver" timeout 900 bun run build >/dev/null
[ -s dist/index.html ] || { echo "panel build produced no dist/index.html" >&2; exit 1; }
mkdir -p "$CPA_DIR/static"
[ -s "$CPA_DIR/static/management.html" ] && cp -f "$CPA_DIR/static/management.html" "$CPA_DIR/static/management.html.prev"
install -m 644 dist/index.html "$CPA_DIR/static/management.html.new" && mv -f "$CPA_DIR/static/management.html.new" "$CPA_DIR/static/management.html"
echo "panel built from $PANEL_REPO@$PANEL_REF ($ver) -> $CPA_DIR/static/management.html"
