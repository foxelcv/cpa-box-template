#!/bin/bash
# usage: deploy-bin.sh <local-binary>   (runs as box on target)
set -e
B=$1; D=/home/box/cli-proxy-api; ts=$(date +%Y%m%d-%H%M%S)
mkdir -p $D/bin-backups
cp -a $D/bin/cli-proxy-api $D/bin-backups/cli-proxy-api.$(cat $D/VERSION 2>/dev/null || echo old).$ts
install -m 755 "$B" $D/bin/cli-proxy-api.new
mv -f $D/bin/cli-proxy-api.new $D/bin/cli-proxy-api
ver=$($D/bin/cli-proxy-api --help 2>&1 | sed -n 's/^CLIProxyAPI Version: \([^,]*\),.*/\1/p')
old=$(cat $D/VERSION); echo "$ver" > $D/VERSION
pid=$(cat $D/cpa.pid 2>/dev/null || true)
[ -n "$pid" ] && kill -0 $pid 2>/dev/null || pid=$(pgrep -u box -f "$D/bin/cli-proxy-api" | head -1)
t0=$(date +%s%N); kill -TERM $pid
for i in $(seq 1 60); do sleep 0.5; c=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8317/v1/models || true); [ "$c" = 401 ] || [ "$c" = 200 ] && break; done
echo "old=$old new=$ver oldpid=$pid newpid=$(pgrep -u box -f "$D/bin/cli-proxy-api" | head -1) http=$c downtime=$(( ($(date +%s%N)-t0)/1000000 ))ms backup=bin-backups/*.$ts"
