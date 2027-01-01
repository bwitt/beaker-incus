#!/bin/bash
# Set up Incus for VMs on a GitHub Actions runner
set -euo pipefail

sudo apt-get update
sudo apt-get install -y incus qemu-system-x86 ovmf genisoimage
sudo incus admin init --minimal
# A group change would only apply to new logins. This opens Incus to every
# local user, which is fine on a throwaway runner but not on a shared host.
sudo chmod 666 /var/lib/incus/unix.socket

# Docker sets the FORWARD policy to DROP, which blocks the Incus bridge
if sudo iptables -n -L DOCKER-USER >/dev/null 2>&1; then
  sudo iptables -I DOCKER-USER -i incusbr0 -j ACCEPT
  sudo iptables -I DOCKER-USER -o incusbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
else
  echo "No DOCKER-USER chain; if VMs cannot reach the network, check the FORWARD policy" >&2
fi
