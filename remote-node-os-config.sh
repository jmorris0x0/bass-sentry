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

# Repair the root filesystem at boot after a power cut instead of stopping.
CMDLINE_TXT=/boot/firmware/cmdline.txt
[ -f "$CMDLINE_TXT" ] || CMDLINE_TXT=/boot/cmdline.txt
grep -q 'fsck.repair=yes' "$CMDLINE_TXT" || sed -i '1 s/$/ fsck.repair=yes/' "$CMDLINE_TXT"

# NetworkManager stops autoconnecting after a few failed associations
# (it blames the PSK) and waits for a reboot. Retry forever instead.
nmcli -g NAME,TYPE connection show | awk -F: '$2 == "802-11-wireless" {print $1}' \
  | while IFS= read -r c; do nmcli connection modify "$c" connection.autoconnect-retries 0; done

# Re-activate Wi-Fi at 3 and 6 minutes without the gateway, reboot at 10. A stuck
# Wi-Fi driver never recovers on its own; the watchdog doesn't fire because the system still runs.
cat > /usr/local/sbin/bass-sentry-netwatch <<'EOL'
#!/bin/bash
LIMIT_MINUTES=10
STATE=/run/bass-sentry-netwatch.count
gw=$(ip route show default | awk '{print $3; exit}')
if [ -n "$gw" ] && ping -c 3 -W 2 "$gw" >/dev/null 2>&1; then
  rm -f "$STATE"
  exit 0
fi
n=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STATE"
logger -t bass-sentry-netwatch "gateway ${gw:-none} unreachable for $n min"
if [ "$n" -eq 3 ] || [ "$n" -eq 6 ]; then
  nmcli -g NAME,TYPE connection show | awk -F: '$2 == "802-11-wireless" {print $1}' \
    | while IFS= read -r c; do timeout 45 nmcli connection up "$c" >/dev/null 2>&1 && logger -t bass-sentry-netwatch "reactivated $c"; done
fi
if [ "$n" -ge "$LIMIT_MINUTES" ]; then
  logger -t bass-sentry-netwatch "rebooting"
  systemctl reboot
fi
EOL
chmod 755 /usr/local/sbin/bass-sentry-netwatch
cat > /etc/systemd/system/bass-sentry-netwatch.service <<EOL
[Unit]
Description=Reboot if the network gateway stays unreachable

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bass-sentry-netwatch
EOL
cat > /etc/systemd/system/bass-sentry-netwatch.timer <<EOL
[Unit]
Description=Check network gateway every minute

[Timer]
OnBootSec=5min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOL

systemctl daemon-reexec
systemctl restart systemd-journald
systemctl enable --now bass-sentry-netwatch.timer

echo "watchdog: $(systemctl show -p RuntimeWatchdogUSec --value), device: $(ls /dev/watchdog 2>/dev/null || echo 'none until reboot')"
echo "journal: $(journalctl --header 2>/dev/null | grep -m1 'File path' || echo unknown)"
echo "netwatch: $(systemctl is-active bass-sentry-netwatch.timer)"
echo "fsck.repair: $(grep -o 'fsck.repair=yes' "$CMDLINE_TXT")"
