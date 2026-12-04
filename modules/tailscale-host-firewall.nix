{ config, lib, ... }:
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
  tables = if ipv6 then "iptables ip6tables" else "iptables";
in {
  options.homelab.tailscaleHostFirewall.enable =
    lib.mkEnableOption "host firewall rules for tailnet input (tailscale netfilter nodivert)";

  config = lib.mkIf cfg.enable {
    services.tailscale.extraSetFlags = [ "--netfilter-mode=nodivert" ];
    # tailscaled-set only ran at boot: a changed flag waited for a reboot. As a
    # lasting unit it is restarted when the flags change.
    systemd.services.tailscaled-set = {
      serviceConfig.RemainAfterExit = true;
      restartTriggers = [ (builtins.toJSON config.services.tailscale.extraSetFlags) ];
    };

    networking.firewall.extraCommands = ''
      # Tailscale's chains, empty until tailscaled fills them.
      for t in ${tables}; do
        $t -w -N ts-forward 2>/dev/null || true
        $t -w -D FORWARD -j ts-forward 2>/dev/null || true
        $t -w -I FORWARD -j ts-forward
        # The nat table may not exist for IPv6 (no ip6table_nat): then
        # tailscale has no IPv6 NAT either.
        if $t -w -t nat -nL POSTROUTING >/dev/null 2>&1; then
          $t -w -t nat -N ts-postrouting 2>/dev/null || true
          $t -w -t nat -D POSTROUTING -j ts-postrouting 2>/dev/null || true
          $t -w -t nat -I POSTROUTING -j ts-postrouting
        fi
      done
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
  };
}
