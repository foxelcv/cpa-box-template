#!/usr/bin/env bash
# Install the four CPA plugins (idempotent). Needs CPA running with plugins.enabled=true (templates/config.yaml.tmpl).
#  All four are built from source from the foxelcv forks (branch dev by default; C-shared .so, needs Go + gcc) and
#  copied to plugins/<os>/<arch>/<id>.so:
#      cpa-key-billing         PLUGIN_KEY_BILLING_REPO / _REF
#      claude-keep-rolling     PLUGIN_KEEP_ROLLING_REPO / _REF
#      claude-cache-keepalive  PLUGIN_CACHE_KEEPALIVE_REPO / _REF
#      usage-dashboard-zduu    PLUGIN_USAGE_DASHBOARD_REPO / _REF  (fork of zduu/cpa-usage-plugin; Go module in go/)
#    These are custom builds: never install/update them from the plugin store (that would replace them).
#  - optional store installs: CPA_STORE_PLUGINS="id@version ..." via the management API (empty by default).
#   install-plugins.sh [--force]    --force rebuilds/reinstalls plugins that are already present
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] && . "$BOX_ENV"
PERSIST_ROOT=${PERSIST_ROOT:-$HOME}
CPA_STORE_PLUGINS=${CPA_STORE_PLUGINS:-}
SRC_PLUGINS=(
  "cpa-key-billing|${PLUGIN_KEY_BILLING_REPO:-https://github.com/foxelcv/cpa-plugin-key-billing.git}|${PLUGIN_KEY_BILLING_REF:-dev}|./cmd/cpa-key-billing|cshared|"
  "claude-keep-rolling|${PLUGIN_KEEP_ROLLING_REPO:-https://github.com/foxelcv/claude-keep-rolling.git}|${PLUGIN_KEEP_ROLLING_REF:-dev}|.||-X main.pluginVersion=@VER@"
  "claude-cache-keepalive|${PLUGIN_CACHE_KEEPALIVE_REPO:-https://github.com/foxelcv/cpa_claude_cache_keep.git}|${PLUGIN_CACHE_KEEPALIVE_REF:-dev}|.||"
  "usage-dashboard-zduu|${PLUGIN_USAGE_DASHBOARD_REPO:-https://github.com/foxelcv/cpa-usage-plugin.git}|${PLUGIN_USAGE_DASHBOARD_REF:-dev}|.|||go"
)
# spec: id|repo|ref|package|tags|extra ldflags (@VER@ = git describe)|module dir inside the repo (default: repo root)
SRC_ROOT=${PLUGIN_SRC_DIR:-$PERSIST_ROOT/build/plugins}
FORCE=0; [ "${1:-}" = --force ] && FORCE=1
M="http://$CPA_HOST:$CPA_PORT/v0/management"
SEC="$CPA_DIR/secrets/management-secret"
[ -s "$SEC" ] || { echo "missing $SEC (plaintext management secret)" >&2; exit 1; }
api() { curl -s -m "${T:-30}" -H "Authorization: Bearer $(cat "$SEC")" -H 'Content-Type: application/json' "$@"; }
# installed = a .so on disk (the management plugin list also shows plugins that only have a config block)
have() { [ -n "$(ls "$PDIR/$1.so" "$PDIR/$1"-v*.so 2>/dev/null)" ]; }
enable() { api -X PATCH -d '{"enabled":true}' "$M/plugins/$1/enabled" -o /dev/null -w '%{http_code}'; }
wait_port() { for _ in $(seq 1 "${1:-60}"); do port_open && return 0; sleep 1; done; return 1; }
wait_port 30 || { echo "CPA is not listening on $CPA_PORT; start it first (start-watchdog.sh)" >&2; exit 1; }
os=linux; arch=$(uname -m); case "$arch" in x86_64) arch=amd64;; aarch64) arch=arm64;; esac
PDIR="$CPA_DIR/plugins/$os/$arch"; mkdir -p "$PDIR"
rc=0; built=0
# --- source builds ---
GO=$(command -v go || echo "${GO_ROOT:-$PERSIST_ROOT/.local/go}/bin/go")
command -v gcc >/dev/null || sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc >/dev/null 2>&1 || true
command -v git >/dev/null || sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git >/dev/null 2>&1 || true
for spec in "${SRC_PLUGINS[@]}"; do
  IFS='|' read -r id repo ref pkg tags xld moddir <<<"$spec"
  dst="$PDIR/$id.so"
  cur=$(ls "$dst" "$PDIR/$id"-v*.so 2>/dev/null | head -1)
  if [ $FORCE = 0 ] && [ -n "$cur" ]; then echo "plugin $id: already present ($cur)"; continue; fi
  if [ ! -x "$GO" ] || ! command -v gcc >/dev/null; then echo "plugin $id: FAILED (needs Go and gcc; cpa-bootstrap.sh installs Go)"; rc=1; continue; fi
  src="$SRC_ROOT/$id"; mkdir -p "$SRC_ROOT"
  if { [ -d "$src/.git" ] || timeout 300 git clone -q "$repo" "$src"; } && timeout 300 git -C "$src" fetch -q origin "$ref" && git -C "$src" checkout -q --detach FETCH_HEAD; then
    ver=$(git -C "$src" describe --tags --always 2>/dev/null | sed 's/^v//')
    if (cd "$src/${moddir:-.}" && mkdir -p "$src/dist" && CGO_ENABLED=1 GOOS=$os GOARCH=$arch GOTOOLCHAIN=auto timeout 1200 "$GO" build -trimpath -buildvcs=false ${tags:+-tags "$tags"} -ldflags "-s -w ${xld//@VER@/$ver}" -buildmode=c-shared -o "$src/dist/$id.so" "$pkg") \
       && install -m 755 "$src/dist/$id.so" "$dst.new" && mv -f "$dst.new" "$dst"; then
      # a store copy (<id>-v<ver>.so) would load the same plugin id twice: park it outside the plugin dir
      for o in "$PDIR/$id"-v*.so; do [ -e "$o" ] && mkdir -p "$CPA_DIR/plugins-replaced" && mv -f "$o" "$CPA_DIR/plugins-replaced/"; done
      echo "plugin $id: built $repo@$ref ($ver) -> $dst"; built=1
    else echo "plugin $id: build FAILED"; rc=1; fi
  else echo "plugin $id: clone/fetch FAILED ($repo@$ref)"; rc=1; fi
done
# a new .so is only loaded at CPA start: restart through the scripts (the watchdog restarts CPA)
if [ $built = 1 ]; then echo "restarting CPA to load new plugins"; "$CPA_DIR/stop.sh" >/dev/null 2>&1 || true; "$CPA_DIR/start.sh" >/dev/null 2>&1 || true; wait_port 120 || { echo "CPA did not come back" >&2; exit 1; }; sleep 3; fi
for spec in "${SRC_PLUGINS[@]}"; do id=${spec%%|*}; [ -n "$(ls "$PDIR/$id.so" "$PDIR/$id"-v*.so 2>/dev/null)" ] && echo "plugin $id: enable HTTP $(enable "$id")"; done
# --- store plugins ---
for p in $CPA_STORE_PLUGINS; do
  id=${p%@*}; ver=""; [ "$p" != "$id" ] && ver=${p#*@}
  if [ $FORCE = 0 ] && have "$id"; then echo "plugin $id: already installed"; continue; fi
  q=""; [ -n "$ver" ] && q="?version=$ver"
  out=$(T=300 api -X POST "$M/plugin-store/$id/install$q" -w ' HTTP%{http_code}')
  case "$out" in *HTTP2??) echo "plugin $id${ver:+ $ver}: installed (enable: HTTP $(enable "$id"))";;
    *) echo "plugin $id: install FAILED: ${out: -300}"; rc=1;; esac
done
exit $rc
