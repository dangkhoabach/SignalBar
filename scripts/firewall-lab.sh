#!/bin/bash
# Starts the firewall lab container (SignalBarCore/Tests/FirewallLab) and
# prints what FirewallLabTests needs. Needs Docker. Stop it with:
#   docker rm -f signalbar-firewall-lab
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="${TMPDIR:-/tmp}"
dir="${tmp%/}/signalbar-firewall-lab"
mkdir -p "$dir"
[ -f "$dir/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -C signalbar-firewall-lab -f "$dir/id_ed25519"
docker build -q -t signalbar-firewall-lab --build-arg PUBKEY="$(cat "$dir/id_ed25519.pub")" SignalBarCore/Tests/FirewallLab >/dev/null
docker rm -f signalbar-firewall-lab >/dev/null 2>&1 || true
# systemd as PID 1 needs a privileged container; the firewall it changes is
# the container's own network namespace.
docker run -d --name signalbar-firewall-lab --hostname firewall-lab --privileged --cgroupns=private \
    -p 127.0.0.1:2222:22 signalbar-firewall-lab >/dev/null
until docker exec signalbar-firewall-lab systemctl is-active --quiet ssh 2>/dev/null; do sleep 1; done
echo "export SIGNALBAR_FIREWALL_LAB=127.0.0.1:2222"
echo "export SIGNALBAR_FIREWALL_LAB_KEY=$dir/id_ed25519"
