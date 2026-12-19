{ config, lib, pkgs, ... }:
# Tailnet ACLs: default deny. Roles are tags, assigned by node name below
# (headscale-tags). Untagged devices of bree's get guest access.
let
  admin = "tag:admin";
  bastion = "tag:bastion";
  relay = "tag:relay";
  vpnExit = "tag:vpn-exit";
  observability = "tag:observability";
  internet = "autogroup:internet:*";

  nodeTags = {
    megakill = [ admin ];
    bree-pixel-9-pro = [ admin ];
    bastion = [ bastion ];
    wheatley = [ relay ];
    atlas = [ relay ];
    airvpn-sweden = [ vpnExit ];
    airvpn-usa = [ vpnExit ];
    airvpn-switzerland = [ vpnExit ];
    observability = [ observability ];
  };

  allow = src: dst: { action = "accept"; inherit src dst; };
  ping = src: dst: map (proto: allow src dst // { inherit proto; }) [ "icmp" "ipv6-icmp" ];
  on = tag: port: "${tag}:${toString port}";

  # The webrtc VM, routed by bastion (bastion/tailscale.nix): LiveKit's own
  # address, offered to tailnet devices for voice. bastion lets only the
  # media ports through.
  webrtcRoute = "10.0.1.5/32";

  policy = {
    tagOwners = lib.genAttrs [ admin bastion relay vpnExit observability ] (_: [ "bree@" ]);
    autoApprovers.routes.${webrtcRoute} = [ bastion ];
    # Users' untagged devices: bree's undeclared ones, liz's.
    groups."group:guests" = [ "bree@" "liz@" ];
    acls = [
      (allow [ admin ] [ "*:*" internet ])
      # Public sites resolve to bastion over MagicDNS.
      (allow [ "group:guests" ] [ internet (on bastion "80,443") ])
      # Fluxer voice for the same devices (LiveKit media, TCP and UDP).
      (allow [ "group:guests" ] [ "10.0.1.5:7881,52000-53999" ])
      # Deploys and backup pulls.
      (allow [ bastion ] [ (on relay 22) (on admin 22) ])
      (allow [ bastion relay admin ] [ (on observability 4317) ])
    ]
    # gatus
    ++ ping [ relay ] [ (on bastion "*") (on relay "*") (on admin "*") ];
  };
  policyFile = pkgs.writeText "headscale-policy.json" (builtins.toJSON policy);

  hs = "${config.services.headscale.package}/bin/headscale";
  jq = "${pkgs.jq}/bin/jq";
  wanted = pkgs.writeText "headscale-node-tags.json" (builtins.toJSON nodeTags);
in {
  services.headscale.settings.policy = {
    mode = "file";
    path = policyFile;
  };

  systemd.services.headscale-tags = {
    description = "Keep tailnet nodes' tags as declared (headscale-policy.nix)";
    after = [ "headscale.service" ];
    requires = [ "headscale.service" ];
    wantedBy = [ "headscale.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      nodes=$(${hs} nodes list -o json)
      # Declared nodes get exactly their tags; undeclared untagged ones are
      # reported. Tags nobody declared (set by hand, via Headplane or an API
      # key) can't be taken off again in Headscale 0.29: such a node is
      # expired instead (cut off until it logs in again, untagged) and the
      # unit fails, which sends an ntfy alert.
      rogue=0
      ${jq} -r --slurpfile want ${wanted} '
        .[] | select(.user.name == "bree" or ((.tags // []) | length) > 0)
        | (.given_name) as $n
        | if ($want[0][$n] != null) then
            (if ((.tags // []) | sort) != ($want[0][$n] | sort)
             then "tag \(.id) \($want[0][$n] | join(",")) \($n)" else empty end)
          elif ((.tags // []) | length) == 0 then "undeclared \(.id) - \($n)"
          elif (((.expiry.seconds // 0) | tonumber) as $e | $e > 0 and $e <= now)
            then "expired \(.id) \(.tags | join(",")) \($n)"
          else "rogue \(.id) \(.tags | join(",")) \($n)" end' <<<"$nodes" > /run/headscale-tags.todo
      while read -r op id tags name; do
        case $op in
          tag)
            echo "tagging $name ($id): $tags"
            ${hs} nodes tag -i "$id" -t "$tags" ;;
          undeclared)
            echo "<4>$name ($id) is not declared in headscale-policy.nix: no tags: guest access only" ;;
          rogue)
            echo "<3>$name ($id) carries undeclared tags ($tags): expiring it"
            ${hs} nodes expire -i "$id"
            rogue=1 ;;
          expired)
            echo "<4>$name ($id) carries undeclared tags ($tags), already expired: delete it (headscale nodes delete -i $id)" ;;
        esac
      done < /run/headscale-tags.todo
      rm -f /run/headscale-tags.todo
      exit $rogue
    '';
  };
  systemd.timers.headscale-tags = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2m"; OnUnitActiveSec = "5m"; };
  };
}
