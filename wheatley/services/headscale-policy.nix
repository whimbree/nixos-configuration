{ config, lib, pkgs, ... }:
# The tailnet's ACL policy: default deny, by tags, no IPs.
#
# - Admins are the untagged devices of user bree (megakill, the phone): all
#   of the tailnet and the exit nodes. In Headscale (0.28+) a tagged node is
#   owned by its tags, not by a user, so "bree@" never matches a server.
# - Every other node of bree's carries tags, set by headscale-tags below from
#   the list here, by node name, at every Headscale start and every 5 minutes.
#   A bree node that is neither an admin device nor in the list is logged out:
#   untagged it would count as an admin.
# - liz: exit nodes, and bastion's web ports (the public sites resolve to
#   bastion's tailnet address over MagicDNS; they are public anyway).
# - Servers and service VMs reach only what they need; the service VMs
#   (AirVPN exit nodes, observability) reach nothing.
let
  # Node name (headscale's given name) -> tags.
  nodeTags = {
    bastion = [ "tag:bastion" ];
    wheatley = [ "tag:relay" ];
    atlas = [ "tag:relay" ];
    airvpn-sweden = [ "tag:vpn-exit" ];
    airvpn-usa = [ "tag:vpn-exit" ];
    observability = [ "tag:observability" ];
  };
  # bree's admin devices: stay untagged.
  adminNodes = [ "megakill" "bree-pixel-9-pro" ];

  allTags = lib.unique (lib.concatLists (lib.attrValues nodeTags));
  otlp = "4317";

  policy = {
    tagOwners = lib.genAttrs allTags (_: [ "bree@" ]);
    acls = [
      # Admins: everything, exit nodes included.
      { action = "accept"; src = [ "bree@" ]; dst = [ "*:*" "autogroup:internet:*" ]; }
      # liz: exit nodes; bastion's web ports.
      { action = "accept"; src = [ "liz@" ]; dst = [ "autogroup:internet:*" "tag:bastion:80,443" ]; }
      # bastion: deploys to the relays; backup pulls from the relays and
      # from megakill (an admin device; no other has SSH).
      { action = "accept"; src = [ "tag:bastion" ]; dst = [ "tag:relay:22" "bree@:22" ]; }
      # The relays' gatus: host checks by ping.
      { action = "accept"; src = [ "tag:relay" ]; proto = "icmp";
        dst = [ "tag:bastion:*" "tag:relay:*" "bree@:*" ]; }
      { action = "accept"; src = [ "tag:relay" ]; proto = "ipv6-icmp";
        dst = [ "tag:bastion:*" "tag:relay:*" "bree@:*" ]; }
      # Telemetry to observability.
      { action = "accept"; src = [ "tag:bastion" "tag:relay" "bree@" ];
        dst = [ "tag:observability:${otlp}" ]; }
    ];
  };
  policyFile = pkgs.writeText "headscale-policy.json" (builtins.toJSON policy);

  hs = "${config.services.headscale.package}/bin/headscale";
  jq = "${pkgs.jq}/bin/jq";
  wanted = pkgs.writeText "headscale-node-tags.json" (builtins.toJSON nodeTags);
  admins = pkgs.writeText "headscale-admin-nodes.json" (builtins.toJSON adminNodes);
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
      # Every admin device must be there under its name, or nothing is done:
      # a renamed admin device would otherwise be logged out as undeclared.
      # (Untagged servers then count as admins: as open as before, no lockout.)
      missing=$(${jq} -r --slurpfile admins ${admins} '
        [.[] | select(.user.name == "bree") | .given_name] as $have
        | $admins[0] - $have | join(" ")' <<<"$nodes")
      if [ -n "$missing" ]; then
        echo "<3>admin devices not found by name: $missing; changing no tags" >&2
        exit 0  # not a failed unit: that would fail (and roll back) a deploy
      fi
      # bree's nodes: tag the declared ones, log out any other untagged one.
      ${jq} -r --slurpfile want ${wanted} --slurpfile admins ${admins} '
        .[] | select(.user.name == "bree")
        | (.given_name) as $n
        | if ($want[0][$n] != null) then
            (if ((.tags // []) | sort) != ($want[0][$n] | sort)
             then "tag \(.id) \($want[0][$n] | join(",")) \($n)" else empty end)
          elif ($admins[0] | index($n)) != null then empty
          elif ((.tags // []) | length) == 0 then "expire \(.id) - \($n)"
          else empty end' <<<"$nodes" |
      while read -r op id tags name; do
        case $op in
          tag)
            echo "tagging $name ($id): $tags"
            ${hs} nodes tag -i "$id" -t "$tags" ;;
          expire)
            echo "<4>$name ($id) is neither an admin device nor declared: logging it out"
            ${hs} nodes expire -i "$id" ;;
        esac
      done
    '';
  };
  systemd.timers.headscale-tags = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2m"; OnUnitActiveSec = "5m"; };
  };
}
