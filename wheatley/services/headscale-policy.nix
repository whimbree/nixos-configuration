{ config, lib, pkgs, ... }:
# The tailnet's ACL policy: default deny, by tags, no IPs.
#
# - Every role is a tag, set by headscale-tags below from the list here, by
#   node name, at every Headscale start and every 5 minutes. Admins too
#   (tag:admin: megakill, the phone): all of the tailnet and the exit nodes.
# - An untagged node of bree's (a new or undeclared device) gets guest access
#   only, like liz: admin access needs its declaration here. In Headscale
#   (0.28+) a tagged node is owned by its tags, not by a user, so "bree@"
#   never matches a declared device.
# - Guests (group:guests, and bree's undeclared devices): exit nodes, and
#   bastion's web ports (the public sites resolve to bastion's tailnet
#   address over MagicDNS; they are public anyway).
# - Servers and service VMs reach only what they need; the service VMs
#   (AirVPN exit nodes, observability) reach nothing.
let
  # Node name (headscale's given name) -> tags.
  nodeTags = {
    megakill = [ "tag:admin" ];
    bree-pixel-9-pro = [ "tag:admin" ];
    bastion = [ "tag:bastion" ];
    wheatley = [ "tag:relay" ];
    atlas = [ "tag:relay" ];
    airvpn-sweden = [ "tag:vpn-exit" ];
    airvpn-usa = [ "tag:vpn-exit" ];
    observability = [ "tag:observability" ];
  };

  allTags = lib.unique (lib.concatLists (lib.attrValues nodeTags));
  otlp = "4317";

  policy = {
    tagOwners = lib.genAttrs allTags (_: [ "bree@" ]);
    # People who get guest access (exit nodes, the sites): one entry each.
    groups."group:guests" = [ "liz@" ];
    acls = [
      # Admins: everything, exit nodes included.
      { action = "accept"; src = [ "tag:admin" ]; dst = [ "*:*" "autogroup:internet:*" ]; }
      # Guests, and bree's undeclared devices: exit nodes; bastion's web ports.
      { action = "accept"; src = [ "group:guests" "bree@" ];
        dst = [ "autogroup:internet:*" "tag:bastion:80,443" ]; }
      # bastion: deploys to the relays; backup pulls from the relays and
      # from megakill (the phone runs no SSH).
      { action = "accept"; src = [ "tag:bastion" ]; dst = [ "tag:relay:22" "tag:admin:22" ]; }
      # The relays' gatus: host checks by ping (bastion, each other, megakill).
      { action = "accept"; src = [ "tag:relay" ]; proto = "icmp";
        dst = [ "tag:bastion:*" "tag:relay:*" "tag:admin:*" ]; }
      { action = "accept"; src = [ "tag:relay" ]; proto = "ipv6-icmp";
        dst = [ "tag:bastion:*" "tag:relay:*" "tag:admin:*" ]; }
      # Telemetry to observability.
      { action = "accept"; src = [ "tag:bastion" "tag:relay" "tag:admin" ];
        dst = [ "tag:observability:${otlp}" ]; }
    ];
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
      # Declared nodes of bree's (or already tagged ones): set their tags.
      # Undeclared untagged ones are only reported: they get nothing anyway.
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
