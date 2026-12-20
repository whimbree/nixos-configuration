{ config, lib, pkgs, ... }:
# Let the host firewall decide what the tailnet may reach on this host.
#
# Tailscale's default netfilter mode puts its own ts-input chain in front of
# nixos-fw, and ts-input accepts everything arriving on tailscale0: per-port
# rules (networking.firewall.interfaces.tailscale0) never applied. In
# "nodivert" mode tailscaled still fills its chains but hooks none of them in;
# here only forwarding and NAT are (exit node, subnet routes), and its
# anti-spoofing rule is kept. Input from the tailnet goes through nixos-fw.
let
  cfg = config.homelab.tailscaleHostFirewall;
  v4 = "100.64.0.0/10";
  v6 = "fd7a:115c:a1e0::/48";
  # Without IPv6 NixOS manages no IPv6 firewall (no ip6 nixos-fw chain), and
  # the tailnet carries no IPv6 here: IPv4 rules only.
  ipv6 = config.networking.enableIPv6;
  nft = config.networking.nftables.enable;
  tables = if ipv6 then "iptables ip6tables" else "iptables";

  # Jumps to tailscale's forwarding and NAT chains, idempotent. Run by the
  # firewall and after tailscaled starts: switching to nodivert removes them.
  hooks = ''
    for t in ${tables}; do
      $t -w -N ts-forward 2>/dev/null || true
      $t -w -C FORWARD -j ts-forward 2>/dev/null || $t -w -I FORWARD -j ts-forward
      # No nat table for IPv6 without ip6table_nat: no IPv6 NAT then.
      if $t -w -t nat -nL POSTROUTING >/dev/null 2>&1; then
        $t -w -t nat -N ts-postrouting 2>/dev/null || true
        $t -w -t nat -C POSTROUTING -j ts-postrouting 2>/dev/null \
          || $t -w -t nat -I POSTROUTING -j ts-postrouting
      fi
    done
  '';
in {
  options.homelab.tailscaleHostFirewall.enable =
    lib.mkEnableOption "host firewall rules for tailnet input (tailscale netfilter nodivert)";

  config = lib.mkIf cfg.enable (lib.mkMerge [{
    # tailscaled-set only ran at boot: a changed flag waited for a reboot. As a
    # lasting unit it is restarted when the flags change.
    systemd.services.tailscaled-set = {
      serviceConfig.RemainAfterExit = true;
      restartTriggers = [ (builtins.toJSON config.services.tailscale.extraSetFlags) ];
    };
  } (lib.mkIf nft {
    # nftables: tailscale writes no rules at all ("off": its own table could
    # not be jumped to from ours anyway); the few it needs are here. Input
    # from the tailnet goes through the host firewall like any other.
    services.tailscale.extraSetFlags = [ "--netfilter-mode=off" ];
    networking.nftables.tables.tailscale = {
      family = "inet";
      content = ''
        chain input {
          type filter hook input priority filter - 1; policy accept;
          # Tailnet addresses only from tailscale0.
          ip saddr ${v4} iifname != "tailscale0" drop
          ${lib.optionalString ipv6 "ip6 saddr ${v6} iifname != \"tailscale0\" drop"}
        }
        chain forward {
          type filter hook forward priority filter - 1; policy accept;
          ip saddr ${v4} iifname != "tailscale0" drop
          ${lib.optionalString ipv6 "ip6 saddr ${v6} iifname != \"tailscale0\" drop"}
        }
        chain postrouting {
          # Exit node, subnet routes: tailnet traffic leaves with this
          # host's address. Port forwards (DNAT) keep the tailnet source, so
          # the destination can tell tailnet devices apart (bastion's gateway).
          # (`ct status != dnat` would compare the whole status, always true.)
          type nat hook postrouting priority srcnat; policy accept;
          iifname "tailscale0" ct status dnat accept
          iifname "tailscale0" oifname != "tailscale0" masquerade
        }
      '';
    };
  }) (lib.mkIf (!nft) {
    services.tailscale.extraSetFlags = [ "--netfilter-mode=nodivert" ];
    systemd.services.tailscale-netfilter-hooks = {
      description = "Hook tailscale's forwarding and NAT chains in (nodivert)";
      after = [ "tailscaled.service" "tailscaled-set.service" "firewall.service" ];
      wantedBy = [ "tailscaled.service" "tailscaled-set.service" ];
      # Restarted with either: a mode change (tailscale set) removes the jumps.
      partOf = [ "tailscaled.service" "tailscaled-set.service" ];
      path = [ config.networking.firewall.package pkgs.gnugrep ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        # Wait until tailscaled has filled its NAT chain (at most 60 s).
        for _ in $(seq 60); do
          iptables -w -t nat -S ts-postrouting 2>/dev/null | grep -q MASQUERADE && break
          sleep 1
        done
        ${hooks}
      '';
    };

    networking.firewall.extraCommands = ''
      ${hooks}
      # Tailnet source addresses only from tailscale0 (ts-input's rule).
      iptables -w -I nixos-fw -s ${v4} ! -i tailscale0 -j DROP
      ${lib.optionalString ipv6 "ip6tables -w -I nixos-fw -s ${v6} ! -i tailscale0 -j DROP"}
    '';
    networking.firewall.extraStopCommands = ''
      for t in ${tables}; do
        $t -w -D FORWARD -j ts-forward 2>/dev/null || true
        $t -w -t nat -D POSTROUTING -j ts-postrouting 2>/dev/null || true
      done
    '';
  })]);
}
