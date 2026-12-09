#!/bin/bash
# Smart deploy: restarts only when a change needs it.
#   export SPLUNK_ADMIN_PW='...'        (needed only when adding a new index)
#   ./scripts/deploy.sh                 normal deploy
#   FORCE_RESTART=1 ./scripts/deploy.sh force restarts
set -euo pipefail

HOST="ec2-user@3.91.101.125"
KEY="$HOME/splunk-lab.pem"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STATE="$ROOT/.last_deployed"
EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "!! You have uncommitted changes. Commit them first."; exit 1
fi

LAST="$(cat "$STATE" 2>/dev/null || true)"
git cat-file -e "${LAST:-x}^{commit}" 2>/dev/null || LAST=$EMPTY_TREE
CHANGED="$(git diff --name-only "$LAST" HEAD)"
if [ -z "$CHANGED" ]; then echo ">> Nothing new to deploy."; exit 0; fi
echo ">> Changed since last deploy:"; echo "$CHANGED" | sed 's/^/   /'

RESTART_SPLUNK=0; RESTART_UF=0; NEW_INDEXES=""

# Forwarder apps changed -> restart only the forwarder
echo "$CHANGED" | grep -q '^deployment-apps/' && RESTART_UF=1

# Server files only read at startup -> restart Splunk
echo "$CHANGED" | grep -Eq '^(cluster-apps|search-apps)/.*/(inputs|outputs|server|web|transforms)\.conf$' && RESTART_SPLUNK=1

# props.conf: index-time settings need restart; EXTRACT/field settings don't
if git diff "$LAST" HEAD -- '*props.conf' | grep -Eq '^[+-][^+-].*(TIME_|LINE_BREAKER|SHOULD_LINEMERGE|TRANSFORMS|SEDCMD|TRUNCATE|DATETIME_CONFIG)'; then
  RESTART_SPLUNK=1
fi

# indexes.conf: brand-new index -> create via REST API (no restart); edits/removals -> restart
IDX_DIFF="$(git diff "$LAST" HEAD -- '*indexes.conf')"
if [ -n "$IDX_DIFF" ]; then
  if echo "$IDX_DIFF" | grep -Eq '^-[^-]'; then
    RESTART_SPLUNK=1
  else
    for name in $(echo "$IDX_DIFF" | grep -E '^\+\[' | tr -d '+[]'); do
      f=$(git grep -l "^\[$name\]" HEAD -- '*indexes.conf' | head -1 | cut -d: -f2)
      frozen=$(awk -v s="[$name]" '$0==s{f=1;next} /^\[/{f=0} f&&/frozenTimePeriodInSecs/{print $3}' "$f")
      maxmb=$(awk -v s="[$name]" '$0==s{f=1;next} /^\[/{f=0} f&&/maxTotalDataSizeMB/{print $3}' "$f")
      app=$(basename "$(dirname "$(dirname "$f")")")
      NEW_INDEXES="$NEW_INDEXES $name:$app:${frozen:-188697600}:${maxmb:-500000}"
    done
  fi
fi

if [ "${FORCE_RESTART:-0}" = "1" ]; then RESTART_SPLUNK=1; RESTART_UF=1; fi
if [ -n "$NEW_INDEXES" ] && [ -z "${SPLUNK_ADMIN_PW:-}" ]; then
  echo "!! New index found. Run: export SPLUNK_ADMIN_PW='your-admin-password'  then deploy again."; exit 1
fi

echo ">> Plan: restart Splunk=$RESTART_SPLUNK | restart forwarder=$RESTART_UF | new indexes via API:${NEW_INDEXES:- none}"

rsync -az --delete -e "ssh -i $KEY" --exclude .git --exclude .last_deployed "$ROOT/" "$HOST:/tmp/splunk-config/"

ssh -i "$KEY" "$HOST" "RESTART_SPLUNK=$RESTART_SPLUNK RESTART_UF=$RESTART_UF NEW_INDEXES='$NEW_INDEXES' PW='${SPLUNK_ADMIN_PW:-}' bash -s" <<'REMOTE'
set -e
for spec in $NEW_INDEXES; do
  IFS=: read -r name app frozen maxmb <<< "$spec"
  echo ">> Creating index $name live via REST API (no restart)"
  curl -sk -o /dev/null -w "   HTTP %{http_code} (201=created, 409=already exists)\n" -u "admin:$PW" \
    "https://localhost:8089/servicesNS/nobody/$app/data/indexes" \
    -d name="$name" -d frozenTimePeriodInSecs="$frozen" -d maxTotalDataSizeMB="$maxmb"
done
for app in /tmp/splunk-config/cluster-apps/* /tmp/splunk-config/search-apps/org_*; do
  sudo rsync -a --delete "$app/" "/opt/splunk/etc/apps/$(basename "$app")/"
done
for app in /tmp/splunk-config/deployment-apps/*; do
  sudo rsync -a --delete "$app/" "/opt/splunkforwarder/etc/apps/$(basename "$app")/"
done
sudo chown -R splunk:splunk /opt/splunk/etc/apps /opt/splunkforwarder/etc/apps
sudo -u splunk /opt/splunk/bin/splunk btool check >/dev/null 2>&1 || echo "!! btool check reported issues"
if [ "$RESTART_SPLUNK" = "1" ]; then echo ">> Restarting Splunk..."; sudo -u splunk /opt/splunk/bin/splunk restart >/dev/null; fi
if [ "$RESTART_UF" = "1" ]; then echo ">> Restarting forwarder..."; sudo -u splunk /opt/splunkforwarder/bin/splunk restart >/dev/null; fi
REMOTE

git rev-parse HEAD > "$STATE"
if [ "$RESTART_SPLUNK" = "0" ]; then
  echo ">> No Splunk restart needed. For search-time changes open http://localhost:8000/en-US/debug/refresh and click Refresh."
  echo "   (Role or time-zone changes: log out and back in.)"
fi
echo ">> Done."
