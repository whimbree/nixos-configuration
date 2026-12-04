# Publishes meta.publicName -> this box's address at Porkbun, creating the
# record the first time. The address is never written down anywhere (the
# repository is public, and a new VPS address then needs no commit).
{ config, lib, pkgs, ... }:
let
  meta = import ./meta.nix;
  zone = "whimsical.cloud";
  name = lib.removeSuffix ".${zone}" meta.publicName;
in {
  systemd.services.publish-address = {
    description = "Point ${meta.publicName} at this box's address";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.curl pkgs.jq pkgs.iproute2 pkgs.dnsutils pkgs.gawk ];
    unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      EnvironmentFile = config.sops.templates."porkbun-credentials".path;
    };
    script = ''
      set -euo pipefail
      # The VPS's public address is on its interface (no NAT): the source
      # address of the default route.
      ip=$(ip -4 route get 1.1.1.1 | awk '{ for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1) }')
      case "$ip" in
        "" | 10.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 192.168.* | 100.*)
          # Behind NAT after all: ask an outside service instead.
          ip=$(curl -4sf --max-time 10 https://icanhazip.com | tr -d '[:space:]') ;;
      esac
      [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "no usable address: '$ip'"; exit 1; }

      published=$(dig +tls +tls-ca +tls-hostname=cloudflare-dns.com +short ${meta.publicName} A @1.1.1.1 | tail -n1)
      if [ "$published" = "$ip" ]; then
        echo "${meta.publicName} already points here"
        exit 0
      fi

      api() {
        curl -sf --max-time 20 -X POST "https://api.porkbun.com/api/json/v3/dns/$1" \
          -H 'Content-Type: application/json' \
          -d "$(jq -n --arg k "$PORKBUN_API_KEY" --arg s "$PORKBUN_SECRET_API_KEY" \
                 --arg ip "$ip" --arg name ${name} \
                 '{apikey: $k, secretapikey: $s, content: $ip, name: $name, type: "A", ttl: "300"}')"
      }
      found=$(api retrieveByNameType/${zone}/A/${name})
      jq -e '.status == "SUCCESS"' <<<"$found" >/dev/null || { echo "Porkbun lookup failed"; exit 1; }
      existing=$(jq '.records | length' <<<"$found")
      if [ "$existing" -eq 0 ]; then
        echo "creating ${meta.publicName} -> $ip"
        api create/${zone} | jq -e '.status == "SUCCESS"' >/dev/null
      else
        echo "updating ${meta.publicName}: $published -> $ip"
        api editByNameType/${zone}/A/${name} | jq -e '.status == "SUCCESS"' >/dev/null
      fi
    '';
  };
  systemd.timers.publish-address = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "15min";
    };
  };
}
