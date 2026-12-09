#!/bin/bash
# Deploy splunk-config apps to the lab EC2 (single-server lab)
set -euo pipefail

HOST="ec2-user@3.91.101.125"
KEY="$HOME/splunk-lab.pem"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo ">> 1/3 Copying repo to the server..."
rsync -az --delete -e "ssh -i $KEY" --exclude .git "$ROOT/" "$HOST:/tmp/splunk-config/"

echo ">> 2/3 Installing apps and restarting..."
ssh -i "$KEY" "$HOST" 'bash -s' <<'REMOTE'
set -e
# indexer + search-head apps -> Splunk server
for app in /tmp/splunk-config/cluster-apps/* /tmp/splunk-config/search-apps/org_*; do
  sudo rsync -a --delete "$app/" "/opt/splunk/etc/apps/$(basename "$app")/"
done
# forwarder apps -> Universal Forwarder
for app in /tmp/splunk-config/deployment-apps/*; do
  sudo rsync -a --delete "$app/" "/opt/splunkforwarder/etc/apps/$(basename "$app")/"
done
sudo chown -R splunk:splunk /opt/splunk/etc/apps /opt/splunkforwarder/etc/apps

echo ">> Checking config syntax..."
sudo -u splunk /opt/splunk/bin/splunk btool check || true

echo ">> Restarting Splunk and the forwarder..."
sudo -u splunk /opt/splunk/bin/splunk restart
sudo -u splunk /opt/splunkforwarder/bin/splunk restart
REMOTE

echo ">> 3/3 Done."
