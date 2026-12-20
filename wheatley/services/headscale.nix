{ config, pkgs, lib, self, edge, observability, ... }:
# headscale, the tailnet's control plane, and headplane, its web UI, as native
# NixOS services (until 2026-11-30 they were containers: headscale 0.25.1,
# headplane 0.5.10). nginx (services/nginx.nix) serves both on
# headscale.whimsical.cloud: headscale on /, headplane on /admin/.
#
# While headscale is down, existing tailnet connections carry on; nothing new
# can join or re-key.
#
# Headplane's "network management" (headplane.net/install/native-mode) is on
# in read-only form: it inspects headscale (integration.proc, the module's
# default) and shows the generated config, which is edited here, not in the
# UI. Its web SSH (the agent) is off: it needs an ACL policy with SSH rules and
# gives whoever controls headplane a shell on every node; a decision of its own.
#
# The database was 0.25.1's; on 2026-11-30 a one-time service (git log -S
# headscale-upgrade-path) migrated it through 0.26.1, 0.27.1 and 0.28.0, as
# headscale only upgrades one minor version at a time. headscale refuses to
# downgrade, so going back means the snapshot taken first as well:
# rpool/safe/services@pre-headscale-0.26.1-20261130-194843.
let
  tailnet = import ../../tailnet.nix;
  gatewayVhosts = self.nixosConfigurations.gateway.config.services.nginx.virtualHosts;
  extraRecords = pkgs.writeText "headscale-extra-records.json" (builtins.toJSON ((map
    # Every name the gateway serves, at bastion, so tailnet devices reach the
    # sites directly instead of via the relay.
    (name: { inherit name; type = "A"; value = tailnet.bastion; })
    (lib.filter (n: n != "_" && !(lib.hasInfix "*" n) && !(lib.elem n edge.tailnetOnly.viaNode))
      (lib.attrNames gatewayVhosts)))
    # Straight to the observability node, which only admin devices may reach.
    ++ [{ name = observability.public.host; type = "A"; value = tailnet.observability; }]
    # bastion's initrd on its unlock tunnel (ssh -J wheatley root@bastion-unlock).
    ++ [{ name = "bastion-unlock.whimsy.ts"; type = "A"; value = edge.tunnel.initrd.ip; }]
    # headplane, served on the tailnet only (services/nginx.nix).
    ++ [{ name = "headplane.whimsical.cloud"; type = "A"; value = tailnet.wheatley; }]));

  stunPort = if edge.enable then 3479 else 3478;

  # ACL policy: services/headscale-policy.nix.
  settings = {
    server_url = "https://headscale.whimsical.cloud:443";
    metrics_listen_addr = "127.0.0.1:9090";
    grpc_listen_addr = "127.0.0.1:50443";
    grpc_allow_insecure = false;
    noise.private_key_path = "/var/lib/headscale/noise_private.key";
    prefixes = {
      v4 = "100.64.0.0/10";
      v6 = "fd7a:115c:a1e0::/48";
      allocation = "sequential";
    };
    derp = {
      server = {
        enabled = true;
        region_id = 999;
        region_code = "headscale";
        region_name = "Headscale Embedded DERP";
        # With edge.enable, 3478 belongs to coturn (forwarded by the relay).
        stun_listen_addr = "0.0.0.0:${toString stunPort}";
        private_key_path = "/var/lib/headscale/derp_server_private.key";
        automatically_add_embedded_derp_region = true;
        # No ipv4/ipv6: clients find the DERP server by server_url's name.
        # The old hand-edited file had the example values 1.2.3.4 and
        # 2001:db8::1, which clients used, so the embedded DERP and its STUN
        # were unreachable.
      };
      urls = [ "https://controlplane.tailscale.com/derpmap/default" ];
      paths = [ ];
      auto_update_enabled = true;
      update_frequency = "3h"; # headscale's default since 0.27
    };
    disable_check_updates = true; # nixpkgs brings the updates
    database = {
      type = "sqlite";
      sqlite = {
        path = "/var/lib/headscale/db.sqlite";
        write_ahead_log = true;
        wal_autocheckpoint = 1000;
      };
    };
    log = { format = "text"; level = "info"; };
    dns = {
      magic_dns = true;
      base_domain = "whimsy.ts";
      # Clients forward to these over DNS over HTTPS only because tailscale knows
      # Cloudflare's DoH endpoint; an unknown resolver would get plain text
      # (megakill/networking.nix relies on this).
      nameservers = {
        global = [ "1.1.1.1" "1.0.0.1" "2606:4700:4700::1111" "2606:4700:4700::1001" ];
        split = { };
      };
      search_domains = [ ];
    } // (if edge.enable
      then { extra_records_path = "${extraRecords}"; }
      else { extra_records = [ ]; });
    logtail.enabled = false;
  };

  dataDir = "/services/headscale/data";
in {
  services.headscale = {
    enable = true;
    address = "127.0.0.1"; # nginx in front
    port = 8080;
    settings = settings // {
      node.ephemeral.inactivity_timeout = "30m";
    };
  };

  services.headplane = {
    enable = true;
    # 0.8.2 (pkgs/headplane): a machine's page now needs permission to view
    # machines, and it's built on Node.js and Go with the eMudhra CA fix.
    package = pkgs.callPackage ../../pkgs/headplane/package.nix { };
    settings = {
      server = {
        host = "127.0.0.1";
        port = 3000;
        cookie_secret_path = config.sops.secrets.headplane_cookie_secret.path;
        cookie_secure = true;
      };
      headscale = {
        url = "http://127.0.0.1:8080";
        public_url = settings.server_url;
      };
    };
  };
  sops.secrets.headplane_cookie_secret.owner = config.services.headscale.user;


  # State in /services, which is snapshotted and backed up (root rolls back).
  fileSystems."/var/lib/headscale" = {
    device = dataDir;
    fsType = "none";
    options = [ "bind" ];
  };
  fileSystems."/var/lib/headplane" = {
    device = "/services/headplane/data";
    fsType = "none";
    options = [ "bind" ];
  };
  # systemd hands both trees to the headscale user on start (StateDirectory=).
  systemd.services.headscale.unitConfig.RequiresMountsFor = [ "/var/lib/headscale" ];
  systemd.services.headplane.unitConfig.RequiresMountsFor = [ "/var/lib/headplane" ];

  # STUN for the embedded DERP.
  networking.firewall.allowedUDPPorts = [ stunPort ];

}
