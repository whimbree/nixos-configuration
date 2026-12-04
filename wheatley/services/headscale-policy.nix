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
    observability = [ observability ];
  };

  allow = src: dst: { action = "accept"; inherit src dst; };
  ping = src: dst: map (proto: allow src dst // { inherit proto; }) [ "icmp" "ipv6-icmp" ];
  on = tag: port: "${tag}:${toString port}";

  policy = {
    tagOwners = lib.genAttrs [ admin bastion relay vpnExit observability ] (_: [ "bree@" ]);
    # Users' untagged devices: bree's undeclared ones, liz's.
    groups."group:guests" = [ "bree@" "liz@" ];
    acls = [
      (allow [ admin ] [ "*:*" internet ])
      # Public sites resolve to bastion over MagicDNS.
      (allow [ "group:guests" ] [ internet (on bastion "80,443") ])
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
      # Declared nodes get their tags; undeclared untagged ones are reported.
      ${jq} -r --slurpfile want ${wanted} '
        .[] | select(.user.name == "bree" or ((.tags // []) | length) > 0)
        | (.given_name) as $n
        | if ($want[0][$n] != null) then
            (if ((.tags // []) | sort) != ($want[0][$n] | sort)
             then "tag \(.id) \($want[0][$n] | join(",")) \($n)" else empty end)
          elif ((.tags // []) | length) == 0 then "undeclared \(.id) - \($n)"
          else empty end' <<<"$nodes" |
      while read -r op id tags name; do
        case $op in
          tag)
            echo "tagging $name ($id): $tags"
            ${hs} nodes tag -i "$id" -t "$tags" ;;
          undeclared)
            echo "<4>$name ($id) is not declared in headscale-policy.nix: no tags: guest access only" ;;
        esac
      done
    '';
  };
  systemd.timers.headscale-tags = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2m"; OnUnitActiveSec = "5m"; };
  };
}
