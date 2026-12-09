#!/bin/bash
# Smart deploy: restarts only when a change needs it.
# Indexes (new or changed settings) are applied LIVE via REST API.
#   read -s "SPLUNK_ADMIN_PW?Splunk admin password: "; export SPLUNK_ADMIN_PW; echo
#   ./scripts/deploy.sh
#   FORCE_RESTART=1 ./scripts/deploy.sh
set -euo pipefail

HOST="ec2-user@3.91.101.125"
KEY="$HOME/splunk-lab.pem"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
STATE="$ROOT/.last_deployed"
PLAN="$ROOT/.index_plan"
EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "!! You have uncommitted changes. Commit them first."; exit 1
fi

LAST="$(cat "$STATE" 2>/dev/null || true)"
git cat-file -e "${LAST:-x}^{commit}" 2>/dev/null || LAST=$EMPTY_TREE
CHANGED="$(git diff --name-only "$LAST" HEAD)"
if [ -z "$CHANGED" ]; then echo ">> Nothing new to deploy."; exit 0; fi
echo ">> Changed since last deploy:"; echo "$CHANGED" | sed 's/^/   /'

RESTART_SPLUNK=0; RESTART_UF=0

# Forwarder apps changed -> restart only the forwarder
echo "$CHANGED" | grep -q '^deployment-apps/' && RESTART_UF=1

# Server files only read at startup -> restart Splunk
echo "$CHANGED" | grep -Eq '^(cluster-apps|search-apps)/.*/(inputs|outputs|server|web|transforms)\.conf$' && RESTART_SPLUNK=1

# props.conf: index-time settings need restart; EXTRACT/field settings don't
if git diff "$LAST" HEAD -- '*props.conf' | grep -Eq '^[+-][^+-].*(TIME_|LINE_BREAKER|SHOULD_LINEMERGE|TRANSFORMS|SEDCMD|TRUNCATE|DATETIME_CONFIG)'; then
  RESTART_SPLUNK=1
fi

# indexes.conf: build a plan of CREATE/UPDATE calls (applied live, no restart)
block() { awk -v s="[$1]" '$0==s{f=1;next} /^\[/{f=0} f && $0 !~ /^[[:space:]]*(#|$)/'; }
: > "$PLAN"
for f in $(echo "$CHANGED" | grep 'indexes\.conf$' || true); do
  app=$(basename "$(dirname "$(dirname "$f")")")
  old_file=$(git show "$LAST:$f" 2>/dev/null || true)
  new_file=$(git show "HEAD:$f" 2>/dev/null || true)
  for name in $(printf '%s\n' "$new_file" | grep -E '^\[' | tr -d '[]'); do
    new_b=$(printf '%s\n' "$new_file" | block "$name")
    old_b=$(printf '%s\n' "$old_file" | block "$name")
    [ "$new_b" = "$old_b" ] && continue
    if [ -n "$old_b" ]; then
      old_p=$(echo "$old_b" | grep -E '^(homePath|coldPath|thawedPath|datatype)' || true)
      new_p=$(echo "$new_b" | grep -E '^(homePath|coldPath|thawedPath|datatype)' || true)
      if [ "$old_p" != "$new_p" ]; then
        echo "!! $name: path/datatype changed -> needs a restart"; RESTART_SPLUNK=1
      fi
    fi
    params=$(echo "$new_b" | grep -Ev '^(homePath|coldPath|thawedPath)' \
      | sed -E 's/[[:space:]]*=[[:space:]]*/=/' | paste -sd'&' -)
    echo "$name $app $params" >> "$PLAN"
  done
  for name in $(printf '%s\n' "$old_file" | grep -E '^\[' | tr -d '[]'); do
    printf '%s\n' "$new_file" | grep -qx "\[$name\]" || \
      echo "!! Index $name was removed from Git. NOT deleted on the server (deleting data is a manual decision)."
  done
done

if [ "${FORCE_RESTART:-0}" = "1" ]; then RESTART_SPLUNK=1; RESTART_UF=1; fi
if [ -s "$PLAN" ] && [ -z "${SPLUNK_ADMIN_PW:-}" ]; then
  echo "!! Index changes found. Set the password first:"
  echo '   read -s "SPLUNK_ADMIN_PW?Splunk admin password: "; export SPLUNK_ADMIN_PW; echo'
  exit 1
fi

echo ">> Plan: restart Splunk=$RESTART_SPLUNK | restart forwarder=$RESTART_UF | index changes via API: $(cut -d' ' -f1 "$PLAN" | paste -sd' ' - | sed 's/^$/none/')"

rsync -az --delete -e "ssh -i $KEY" --exclude .git --exclude .last_deployed "$ROOT/" "$HOST:/tmp/splunk-config/"

ssh -i "$KEY" "$HOST" "RESTART_SPLUNK=$RESTART_SPLUNK RESTART_UF=$RESTART_UF PW='${SPLUNK_ADMIN_PW:-}' bash -s" <<'REMOTE'
set -e
API="https://localhost:8089/servicesNS/nobody"
if [ -s /tmp/splunk-config/.index_plan ]; then
  while read -r name app params; do
    # try to create; if it already exists (409), update its settings instead
    code=$(curl -sk -o /tmp/idx_resp -w "%{http_code}" -u "admin:$PW" "$API/$app/data/indexes" -d "name=$name&$params")
    action=CREATE
    if [ "$code" = "409" ]; then
      upd=$(echo "$params" | tr '&' '\n' | grep -v '^datatype=' | paste -sd'&' -)
      code=$(curl -sk -o /tmp/idx_resp -w "%{http_code}" -u "admin:$PW" "$API/$app/data/indexes/$name" -d "$upd")
      action=UPDATE
    fi
    echo ">> $action $name (live, no restart) -> HTTP $code"
    if [ "$code" -ge 300 ]; then grep -o '<msg[^>]*>[^<]*' /tmp/idx_resp | sed 's/<msg[^>]*>/   /' || true; fi
  done < /tmp/splunk-config/.index_plan
fi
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
  echo ">> No Splunk restart. For search-time changes open http://localhost:8000/en-US/debug/refresh and click Refresh."
fi
echo ">> Done."
