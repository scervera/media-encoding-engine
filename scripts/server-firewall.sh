#!/usr/bin/env bash
# Lets only Cloudflare reach ports 80 and 443 on the API server. SSH is not
# touched.
#
#   scripts/server-firewall.sh [host]      # default: ENGINE_SERVER or 107.6.54.18
#
# kamal-proxy's ports are published by Docker, and Docker's rules come before
# ufw's, so ufw can't filter them. The rules go in Docker's DOCKER-USER chain,
# which only sees traffic on its way into containers. A systemd unit puts them
# back after a reboot or a Docker restart.
#
# The ranges come from api/lib/media_engine/cloudflare_proxies.rb, the same
# list the API trusts for client addresses. The server has no public IPv6
# address and the DNS record is IPv4 only, so only IPv4 is filtered. Run this
# again after updating that list. Safe to run more than once.
set -euo pipefail
cd "$(dirname "$0")/.."
host=${1:-${ENGINE_SERVER:-107.6.54.18}}

ranges=$(ruby -e 'require_relative "api/lib/media_engine/cloudflare_proxies"
  MediaEngine::CloudflareProxies::RANGES.select(&:ipv4?).each { puts "#{_1}/#{_1.prefix}" }')
[ "$(echo "$ranges" | wc -l)" -ge 10 ] || { echo "too few Cloudflare ranges found" >&2; exit 1; }

rules=$(mktemp)
trap 'rm -f "$rules"' EXIT
{
  echo '#!/bin/sh'
  echo '# Installed by scripts/server-firewall.sh. Only Cloudflare may reach 80 and 443.'
  echo 'set -e'
  echo 'iface=$(ip -o route get 1.1.1.1 | sed -n "s/.* dev \([^ ]*\).*/\1/p")'
  echo 'iptables -N CLOUDFLARE-ONLY 2>/dev/null || iptables -F CLOUDFLARE-ONLY'
  for range in $ranges; do echo "iptables -A CLOUDFLARE-ONLY -s $range -j RETURN"; done
  echo 'iptables -A CLOUDFLARE-ONLY -j DROP'
  # Only new connections arriving from outside; replies and container traffic pass.
  echo 'rule="-i $iface -p tcp -m multiport --dports 80,443 -m conntrack --ctstate NEW -j CLOUDFLARE-ONLY"'
  echo 'iptables -C DOCKER-USER $rule 2>/dev/null || iptables -I DOCKER-USER $rule'
} > "$rules"

unit='[Unit]
Description=Only Cloudflare may reach ports 80 and 443 (media engine)
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/media-engine-firewall

[Install]
WantedBy=docker.service'

scp -q "$rules" "root@$host:/usr/local/sbin/media-engine-firewall"
ssh "root@$host" "chmod 755 /usr/local/sbin/media-engine-firewall &&
  printf '%s\n' '$unit' > /etc/systemd/system/media-engine-firewall.service &&
  systemctl daemon-reload && systemctl enable --quiet media-engine-firewall &&
  systemctl restart media-engine-firewall &&
  echo 'DOCKER-USER:' && iptables -S DOCKER-USER &&
  echo \"CLOUDFLARE-ONLY: \$(iptables -S CLOUDFLARE-ONLY | grep -c RETURN) ranges, then DROP\""
