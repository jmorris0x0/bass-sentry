#!/bin/bash
# Mac base station setup for unattended running. Run once from the repo root.
set -euo pipefail

REPO_DIR=$(pwd)
LABEL=com.bass-sentry.advertise
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$REPO_DIR/advertise-service.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/bass-advertise.log</string>
  <key>StandardErrorPath</key><string>/tmp/bass-advertise.log</string>
</dict>
</plist>
EOL

# Replace any copy started by `make run` (dns-sd outlives its parent script).
pkill -f advertise-service.sh 2>/dev/null || true
pkill -f "_telemetryservice._tcp" 2>/dev/null || true
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"

sudo pmset -a sleep 0 disksleep 0 autorestart 1
# macOS auto-installs reboot the machine.
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false

check() { if eval "$2" >/dev/null 2>&1; then echo "  OK   $1"; else echo "  FIX  $1"; fi; }
echo "Unattended checks:"
check "hostname is bass-mini.local" '[ "$(scutil --get LocalHostName)" = bass-mini ]'
check "FileVault off (blocks auto-login)" 'fdesetup status | grep -q "FileVault is Off"'
check "auto-login enabled" 'defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser'
check "Docker Desktop starts at login" 'grep -q "\"AutoStart\": *true" "$HOME/Library/Group Containers/group.com.docker/settings-store.json"'
check "mDNS advert running" 'launchctl print "gui/$(id -u)/$LABEL" | grep -q "state = running"'
check "restart after power loss" 'pmset -g | grep -q "autorestart *1"'
