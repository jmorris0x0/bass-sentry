#!/bin/bash
# Brings a remote node to a known state. Runs on the node as the service user,
# piped over SSH (see fleet-harden.sh). Order matters on a node that may freeze
# minutes after boot: diagnostics first, then the watchdog, then the slow parts.
# Optional env: BASE_KEY, a public key to authorize for the base station.
SERVICE=bass_sentry_remote_node
REPO=~/bass-sentry

echo "== node: $(hostname), up $(uptime -p), $(tr -d '\0' < /proc/device-tree/model)"
echo "== code: $(git -C $REPO log -1 --format='%h %s')"
echo "== throttled: $(vcgencmd get_throttled 2>&1), $(vcgencmd measure_temp 2>&1)"
echo "== boots"; sudo journalctl --list-boots --no-pager 2>/dev/null | tail -4
echo "== end of previous boot"
sudo journalctl -b -1 --no-pager -o short-iso 2>/dev/null \
  | grep -v -E 'Queue full|chanspec|Discovering master node' | tail -40
echo "== kernel warnings this boot"
sudo dmesg | grep -i -E 'voltage|mmc|i/o error|ext4-fs error|watchdog|oops|hung' | tail -10

# A watchdog first, so a freeze during the rest reboots the node.
sudo mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nRuntimeWatchdogSec=15\n' | sudo tee /etc/systemd/system.conf.d/watchdog.conf >/dev/null
sudo systemctl daemon-reexec
echo "== watchdog: $(systemctl show -p RuntimeWatchdogUSec --value)"

if [ -n "${BASE_KEY:-}" ]; then
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  grep -qxF "$BASE_KEY" ~/.ssh/authorized_keys 2>/dev/null || echo "$BASE_KEY" >> ~/.ssh/authorized_keys
  chmod 600 ~/.ssh/authorized_keys
  echo "== base station key authorized"
fi

# The rest runs detached so a dropped SSH session can't interrupt it.
cat > /var/tmp/bass-deploy.sh <<'EOF'
#!/bin/bash
exec 9>/var/tmp/bass-deploy.lock
flock -n 9 || { echo "another deploy is running"; exit 0; }
SERVICE=bass_sentry_remote_node
cd ~/bass-sentry || { echo "NO REPO"; exit 1; }
date
OLD=$(git rev-parse HEAD)
echo "old: $(git log -1 --format='%h %s')"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then echo "DIRTY"; git status --porcelain; exit 1; fi
git pull --ff-only || { echo "PULL FAILED"; exit 1; }
echo "new: $(git log -1 --format='%h %s')"
sudo ./remote-node-os-config.sh

START=$(date '+%Y-%m-%d %H:%M:%S')
sudo systemctl restart $SERVICE
sleep 10
PID=$(systemctl show $SERVICE -p MainPID --value)
sleep 170
LOG=$(sudo journalctl -u $SERVICE --since "$START" --no-pager -o short-iso)
healthy=1
systemctl is-active --quiet $SERVICE || { echo "CHECK: not active"; healthy=0; }
[ "$(systemctl show $SERVICE -p MainPID --value)" = "$PID" ] || { echo "CHECK: service restarted"; healthy=0; }
echo "$LOG" | grep -q "Audio stream open" || { echo "CHECK: no audio stream"; healthy=0; }
echo "$LOG" | grep -q "MQTT connected successfully" || { echo "CHECK: no MQTT connection"; healthy=0; }
echo "$LOG" | grep -q -E "Traceback|exited \(code" && { echo "CHECK: crash in log"; healthy=0; }
echo "$LOG" | tail -25
if [ $healthy = 1 ]; then
  echo DEPLOY_OK
else
  echo "ROLLING BACK code to $OLD (OS settings stay)"
  git reset --hard "$OLD"
  sudo systemctl restart $SERVICE
  sleep 30
  systemctl is-active $SERVICE
  echo ROLLED_BACK
fi
date
EOF
chmod +x /var/tmp/bass-deploy.sh
(nohup /var/tmp/bass-deploy.sh > /var/tmp/bass-deploy.log 2>&1 < /dev/null &)
echo "== deploy started, log: /var/tmp/bass-deploy.log"
