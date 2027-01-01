#!/usr/bin/python3
"""Ships this node's system journal to the base station's Graylog GELF UDP input.

The saved cursor only advances after a batch is sent while the base station is
reachable, so lines logged during a network outage are sent once it returns.
The bass-sentry service is skipped because it logs to Graylog itself.
"""
import json
import os
import socket
import subprocess
import sys
import time
import zlib

HOST = os.environ.get("LOGSHIP_HOST", "bass-mini.local")
PORT = int(os.environ.get("LOGSHIP_PORT", "12201"))
CURSOR_FILE = os.environ.get("LOGSHIP_CURSOR", "/var/lib/bass-sentry-logship/cursor")
SKIP_UNITS = {"bass_sentry_remote_node.service", "bass-sentry-logship.service"}
BATCH = 500


def reachable(addr):
    try:
        socket.create_connection((addr, 80), timeout=3).close()
        return True
    except OSError:
        return False


def read_batch(cursor):
    # journalctl -n keeps the newest lines; stream instead to take the oldest BATCH.
    cmd = ["journalctl", "-o", "json", "--no-pager"]
    cmd += ["--after-cursor", cursor] if cursor else ["-b"]
    entries = []
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True) as p:
        for line in p.stdout:
            if line.startswith("{"):
                entries.append(json.loads(line))
            if len(entries) >= BATCH:
                p.kill()
                break
    return entries


def text(value):
    if isinstance(value, list):
        return bytes(value).decode("utf-8", "replace")
    return str(value or "")


def gelf(entry, host):
    return zlib.compress(json.dumps({
        "version": "1.1",
        "host": host,
        "short_message": text(entry.get("MESSAGE"))[:4000] or "-",
        "timestamp": int(entry["__REALTIME_TIMESTAMP"]) / 1e6,
        "level": int(entry.get("PRIORITY", 6)),
        "_ident": text(entry.get("SYSLOG_IDENTIFIER")),
        "_unit": text(entry.get("_SYSTEMD_UNIT")),
        "_source": "journal",
    }).encode())


def main():
    host = socket.gethostname()
    os.makedirs(os.path.dirname(CURSOR_FILE), exist_ok=True)
    cursor = open(CURSOR_FILE).read().strip() if os.path.exists(CURSOR_FILE) else None
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    while True:
        try:
            addr = socket.gethostbyname(HOST)
        except OSError:
            time.sleep(15)
            continue
        if not reachable(addr):
            time.sleep(15)
            continue
        entries = read_batch(cursor)
        for e in entries:
            if text(e.get("_SYSTEMD_UNIT")) not in SKIP_UNITS:
                sock.sendto(gelf(e, host), (addr, PORT))
                time.sleep(0.002)
        if entries:
            cursor = entries[-1]["__CURSOR"]
            with open(CURSOR_FILE + ".tmp", "w") as f:
                f.write(cursor)
            os.replace(CURSOR_FILE + ".tmp", CURSOR_FILE)
        if len(entries) < BATCH:
            time.sleep(5)


if __name__ == "__main__":
    sys.exit(main())
