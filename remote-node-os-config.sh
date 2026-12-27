#!/bin/bash
# OS settings for unattended remote nodes. Idempotent; run as root.
set -euo pipefail

# Reboot if the kernel or systemd hangs. The BCM2835 watchdog maxes out at 15 s.
CONFIG_TXT=/boot/firmware/config.txt
[ -f "$CONFIG_TXT" ] || CONFIG_TXT=/boot/config.txt
grep -q '^dtparam=watchdog=on' "$CONFIG_TXT" || echo 'dtparam=watchdog=on' >> "$CONFIG_TXT"
mkdir -p /etc/systemd/system.conf.d
cat > /etc/systemd/system.conf.d/watchdog.conf <<EOL
[Manager]
RuntimeWatchdogSec=15
EOL

# Keep the journal in RAM to spare the SD card. Logs don't survive a reboot.
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/volatile.conf <<EOL
[Journal]
Storage=volatile
RuntimeMaxUse=50M
EOL

systemctl daemon-reexec
systemctl restart systemd-journald

echo "watchdog: $(systemctl show -p RuntimeWatchdogUSec --value), device: $(ls /dev/watchdog 2>/dev/null || echo 'none until reboot')"
echo "journal: $(journalctl --header 2>/dev/null | grep -m1 'File path' || echo unknown)"
