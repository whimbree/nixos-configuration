{ config, pkgs, ... }: {
  # enable tailscale
  # Tailnet DNS for the tailnet's own names only (whimsy.ts: `ssh bastion`),
  # set below; everything else through Cloudflare over TLS. Tailscale would
  # take every name (~.), giving gatus and lego the tailnet's extra records
  # instead of the public answers, and making this host's DNS depend on the
  # headscale it runs.
  services.tailscale = {
    enable = true;
    extraSetFlags = [ "--accept-dns=false" ];
  };

  systemd.services.tailscale-dns-whimsy = {
    description = "Resolve the tailnet's own names (whimsy.ts) through tailscale";
    # After tailscaled-set has applied --accept-dns=false, or tailscale would
    # take the link back; also on every switch, not only when tailscaled starts.
    after = [ "tailscaled.service" "tailscaled-set.service" ];
    bindsTo = [ "tailscaled.service" ];
    wantedBy = [ "tailscaled.service" "multi-user.target" ];
    restartTriggers = [ (builtins.toJSON config.services.tailscale.extraSetFlags) ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.systemd pkgs.iproute2 ];
    script = ''
      for _ in $(seq 60); do ip link show tailscale0 >/dev/null 2>&1 && break; sleep 1; done
      resolvectl dns tailscale0 100.100.100.100
      resolvectl domain tailscale0 whimsy.ts
      resolvectl default-route tailscale0 false
      # tailscale's resolver is on this machine: no TLS to it, and its
      # made-up .ts names carry no DNSSEC.
      resolvectl dnsovertls tailscale0 no
      resolvectl dnssec tailscale0 no
    '';
  };

  # Headscale (our control plane) runs on this same host behind nginx, so on a
  # cold boot tailscaled can come up before Headscale is serving, leaving the
  # node disconnected until a manual `tailscale up`. Run that command
  # automatically and keep retrying until Headscale answers; once it succeeds
  # once, tailscaled maintains the connection on its own. `tailscale up` is
  # idempotent, so this is a no-op when already connected.
  systemd.services.tailscale-autoconnect = {
    description = "Connect to Headscale (retry until reachable)";
    after = [
      "tailscaled.service"
      "headscale.service"
      "nginx.service"
      "network-online.target"
    ];
    wants = [ "tailscaled.service" "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      # The control plane may not be serving yet right after boot, and
      # `tailscale up` blocks indefinitely rather than failing -- so bound each
      # attempt with `timeout`: if it makes no progress within 20s, kill it and
      # retry. A healthy connect finishes in a few seconds; 20s only trips when
      # Headscale is unreachable. Retry for ~10 minutes; after one success
      # tailscaled keeps the connection alive across transient outages on its own.
      # Already connected (a switch, not a boot): nothing to do. Otherwise
      # `tailscale up` must restate every non-default setting, or it refuses.
      if ${pkgs.tailscale}/bin/tailscale status --json 2>/dev/null \
          | ${pkgs.gnugrep}/bin/grep -q '"BackendState": *"Running"'; then
        echo "tailscale-autoconnect: already connected" >&2
        exit 0
      fi
      for _ in $(seq 1 60); do
        if ${pkgs.coreutils}/bin/timeout --kill-after=5s 20s \
            ${pkgs.tailscale}/bin/tailscale up \
              --advertise-exit-node \
              --accept-dns=false \
              --login-server=https://headscale.whimsical.cloud; then
          echo "tailscale-autoconnect: connected to Headscale!" >&2
          ${pkgs.tailscale}/bin/tailscale status >&2 || true
          exit 0
        fi
        echo "tailscale-autoconnect: attempt timed out or failed, retrying..." >&2
        sleep 10
      done
      echo "tailscale-autoconnect: Headscale not reachable after retries" >&2
      exit 1
    '';
  };

  networking.firewall = {
    # allow the Tailscale UDP port through the firewall
    allowedUDPPorts = [ 41641 ];
    # allow Tailscale exit nodes to work
    checkReversePath = "loose";
    # From the tailnet only SSH (SOCKS: services.nix; 80/443 are public), not
    # blanket trust: if the headscale ACLs were ever rewritten, other ports
    # stay closed.
    interfaces.tailscale0.allowedTCPPorts = [ 22 ];
  };
  # ...which only holds with tailscale's own accept-all chain unhooked.
  homelab.tailscaleHostFirewall.enable = true;

  # disable SSH access through the firewall, only way in will be through tailscale
  services.openssh.openFirewall = false;

  # make the tailscale binary available to all users
  environment.systemPackages = [ pkgs.tailscale ];

  # needed for tailscale exit node
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;

  # BBR + UDP GRO forwarding on the uplink (modules/tailscale-performance.nix).
  homelab.tailscalePerformance = {
    enable = true;
    uplink = "ens3";
  };
}
