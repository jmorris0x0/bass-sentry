#!/bin/bash
# Runs remote-node-harden.sh on remote nodes through the base station and
# reports the result. With --watch, waits for each node to come online first.
#   BASE=user@host ./fleet-harden.sh [--watch] sound-pi-1 sound-pi-2
# All node traffic is multiplexed over one SSH connection to the base station,
# so repeated connections don't trip the gateway's SSH scan detection.
set -u
cd "$(dirname "$0")"
BASE=${BASE:-bass-mini.local}
SSH_USER=${SSH_USER:-sound}
LOG_DIR=${LOG_DIR:-./harden-logs}
WATCH=0
[ "${1:-}" = "--watch" ] && { WATCH=1; shift; }
NODES=("$@")
[ ${#NODES[@]} -gt 0 ] || { echo "usage: BASE=user@host $0 [--watch] node..."; exit 2; }
mkdir -p "$LOG_DIR"

CTL="$HOME/.ssh/cm-bass-base"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=60 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
base() { ssh "${SSH_OPTS[@]}" -o HostKeyAlias=bass-mini.local -o ControlMaster=auto -o ControlPath="$CTL" -o ControlPersist=2h "$BASE" "$@"; }
node() {
  local n=$1; shift
  ssh "${SSH_OPTS[@]}" -o HostKeyAlias="$n.local" \
    -o ProxyCommand="ssh ${SSH_OPTS[*]} -o HostKeyAlias=bass-mini.local -o ControlMaster=auto -o ControlPath=$CTL -o ControlPersist=2h $BASE -W $n.local:22" \
    "$SSH_USER@$n.local" "$@"
}
log() { echo "$(date '+%F %T') $*"; }

BASE_KEY=$(base '[ -f ~/.ssh/bass_fleet ] || ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/bass_fleet -C bass-sentry-base; cat ~/.ssh/bass_fleet.pub') \
  || { log "cannot reach base station $BASE"; exit 1; }

harden() {
  local n=$1 out="$LOG_DIR/$1-$(date +%Y%m%d-%H%M%S).log"
  log "$n: hardening, diagnostics in $out"
  node "$n" "BASE_KEY='$BASE_KEY' bash -s" < remote-node-harden.sh > "$out" 2>&1 || { log "$n: harden failed"; tail -3 "$out"; return 1; }
  grep -E '^== (node|code|throttled|watchdog)' "$out"
  sleep 200
  for _ in $(seq 1 40); do
    if node "$n" 'cat /var/tmp/bass-deploy.log' > "$out.deploy" 2>/dev/null < /dev/null \
       && grep -q -E 'DEPLOY_OK|ROLLED_BACK|DIRTY|PULL FAILED|NO REPO' "$out.deploy"; then
      log "$n: $(grep -m1 -o -E 'DEPLOY_OK|ROLLED_BACK|DIRTY|PULL FAILED|NO REPO' "$out.deploy")"
      grep -E '^(old|new|CHECK|watchdog|journal|netwatch|fsck)' "$out.deploy"
      return 0
    fi
    sleep 15
  done
  log "$n: no deploy result yet, see /var/tmp/bass-deploy.log on the node"
  return 1
}

pending=("${NODES[@]}")
while [ ${#pending[@]} -gt 0 ]; do
  still=()
  for n in "${pending[@]}"; do
    if base "ping -c 1 -W 3000 $n.local >/dev/null 2>&1"; then
      harden "$n" || still+=("$n")
    else
      [ $WATCH = 1 ] && still+=("$n") || log "$n: not reachable"
    fi
  done
  pending=(${still[@]+"${still[@]}"})
  [ $WATCH = 1 ] || break
  [ ${#pending[@]} -gt 0 ] && sleep 30
done
log "done"
