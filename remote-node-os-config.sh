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

# Keep the journal on disk, capped, so the cause of a reboot survives it.
# Synced once a minute to limit SD card writes.
mkdir -p /etc/systemd/journald.conf.d /var/log/journal
rm -f /etc/systemd/journald.conf.d/volatile.conf
cat > /etc/systemd/journald.conf.d/persistent.conf <<EOL
[Journal]
Storage=persistent
SystemMaxUse=64M
SyncIntervalSec=1min
EOL

# Repair the root filesystem at boot after a power cut instead of stopping.
CMDLINE_TXT=/boot/firmware/cmdline.txt
[ -f "$CMDLINE_TXT" ] || CMDLINE_TXT=/boot/cmdline.txt
grep -q 'fsck.repair=yes' "$CMDLINE_TXT" || sed -i '1 s/$/ fsck.repair=yes/' "$CMDLINE_TXT"

# The BCM4345 Wi-Fi firmware mishandles its own roaming and SAE/supplicant offload.
# Current Raspberry Pi OS disables them in /lib/modprobe.d/rpi-brcmfmac.conf; older
# images don't. Takes effect at the next driver load (reboot).
[ -f /lib/modprobe.d/rpi-brcmfmac.conf ] \
  || echo 'options brcmfmac roamoff=1 feature_disable=0x282000' > /etc/modprobe.d/brcmfmac.conf

# Prefer 2.4 GHz via a copy of the Wi-Fi profile: on 5 GHz wpa_supplicant roams to farther
# APs with wider channels, UAP-AC-Pro 5 GHz radios reject the Pi, and after a failed
# association the driver fails every attempt until reboot. The original profile is an
# any-band fallback that retries forever; the copy gives up after 3 failures.
WIFI=$(nmcli -g NAME,TYPE connection show | awk -F: '$2 == "802-11-wireless" && $1 !~ /-2g$/ {print $1; exit}')
if [ -n "$WIFI" ]; then
  nmcli connection modify "$WIFI" 802-11-wireless.band "" connection.autoconnect-priority 0 \
    connection.autoconnect-retries 0
  nmcli -g NAME connection show | grep -qx "$WIFI-2g" || nmcli connection clone "$WIFI" "$WIFI-2g" >/dev/null
  nmcli connection modify "$WIFI-2g" 802-11-wireless.band bg connection.autoconnect-priority 10 \
    connection.autoconnect-retries 3
fi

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
  # NetworkManager picks the highest-priority Wi-Fi profile it can reach.
  timeout 60 nmcli device connect wlan0 >/dev/null 2>&1 && logger -t bass-sentry-netwatch "reconnected wlan0"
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

# Ship the system journal to the base station's Graylog (GELF UDP 12201).
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ -f "$SCRIPT_DIR/remote-node/logship.py" ]; then
  install -m 755 "$SCRIPT_DIR/remote-node/logship.py" /usr/local/sbin/bass-sentry-logship
  cat > /etc/systemd/system/bass-sentry-logship.service <<EOL
[Unit]
Description=Ship the system journal to the base station's Graylog
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/sbin/bass-sentry-logship
Restart=always
RestartSec=30

[Install]
WantedBy=multi-user.target
EOL
fi

systemctl daemon-reexec
systemctl restart systemd-journald && journalctl --flush
systemctl enable --now bass-sentry-netwatch.timer
if [ -f /etc/systemd/system/bass-sentry-logship.service ]; then
  systemctl enable bass-sentry-logship.service
  systemctl restart bass-sentry-logship.service
fi

echo "watchdog: $(systemctl show -p RuntimeWatchdogUSec --value), device: $(ls /dev/watchdog 2>/dev/null || echo 'none until reboot')"
echo "journal: $(journalctl --header 2>/dev/null | grep -m1 'File path' || echo unknown)"
echo "netwatch: $(systemctl is-active bass-sentry-netwatch.timer), logship: $(systemctl is-active bass-sentry-logship.service 2>/dev/null)"
echo "fsck.repair: $(grep -o 'fsck.repair=yes' "$CMDLINE_TXT")"
