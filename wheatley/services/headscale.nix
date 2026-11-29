{ config, pkgs, lib, self, edge, ... }:
let
  # Every name the gateway serves, pointed at bastion's tailnet address, so
  # tailnet devices reach the sites directly instead of via the relay. Read
  # by headscale through dns.extra_records_path in its config.yaml.
  gatewayVhosts = self.nixosConfigurations.gateway.config.services.nginx.virtualHosts;
  extraRecords = pkgs.writeText "headscale-extra-records.json" (builtins.toJSON ((map
    (name: { inherit name; type = "A"; value = edge.tunnel.home.tailnetIp; })
    (lib.filter (n: n != "_" && !(lib.hasInfix "*" n)) (lib.attrNames gatewayVhosts)))
    # bastion's initrd on its unlock tunnel (ssh -J wheatley root@bastion-unlock).
    ++ [{ name = "bastion-unlock.whimsy.ts"; type = "A"; value = edge.tunnel.initrd.ip; }]));

  # headscale's config.yaml, generated here instead of edited by hand in
  # /services/headscale/config. Off until it's deployed with someone at
  # hand: a broken config takes down the tailnet's control plane (existing
  # connections carry on; nothing new can join or re-key). Switching on:
  #   1. compare with the live file; only derp.server.ipv4/ipv6 should differ:
  #      nix build .#nixosConfigurations.wheatley.config.headscaleConfig  (prints the path)
  #   2. set managedConfig = true, deploy wheatley, then check
  #      `tailscale status` on a few nodes and curl https://headscale.whimsical.cloud/health
  # Rolling back: set it to false again; the hand-edited file is still there.
  managedConfig = false;

  settings = {
    server_url = "https://headscale.whimsical.cloud:443";
    listen_addr = "0.0.0.0:8080";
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
        # See the published ports below.
        stun_listen_addr = if edge.enable then "0.0.0.0:3479" else "0.0.0.0:3478";
        private_key_path = "/var/lib/headscale/derp_server_private.key";
        automatically_add_embedded_derp_region = true;
        # No ipv4/ipv6: clients then find the DERP server by server_url's
        # name. The hand-edited file had the example values 1.2.3.4 and
        # 2001:db8::1, which clients used, so the embedded DERP and its STUN
        # were unreachable.
      };
      urls = [ "https://controlplane.tailscale.com/derpmap/default" ];
      paths = [ ];
      auto_update_enabled = true;
      update_frequency = "24h";
    };
    disable_check_updates = false;
    ephemeral_node_inactivity_timeout = "30m";
    database = {
      type = "sqlite";
      debug = false;
      gorm = {
        prepare_stmt = true;
        parameterized_queries = true;
        skip_err_record_not_found = true;
        slow_threshold = 1000;
      };
      sqlite = {
        path = "/var/lib/headscale/db.sqlite";
        write_ahead_log = true;
        wal_autocheckpoint = 1000;
      };
    };
    # TLS is nginx's job (wheatley/services/nginx.nix); headscale's own
    # ACME stays off.
    acme_url = "https://acme-v02.api.letsencrypt.org/directory";
    acme_email = "";
    tls_letsencrypt_hostname = "";
    tls_letsencrypt_cache_dir = "/var/lib/headscale/cache";
    tls_letsencrypt_challenge_type = "HTTP-01";
    tls_letsencrypt_listen = ":http";
    tls_cert_path = "";
    tls_key_path = "";
    log = { format = "text"; level = "info"; };
    policy = { mode = "file"; path = ""; };
    dns = {
      magic_dns = true;
      base_domain = "whimsy.ts";
      nameservers = {
        global = [ "1.1.1.1" "1.0.0.1" "2606:4700:4700::1111" "2606:4700:4700::1001" ];
        split = { };
      };
      search_domains = [ ];
    } // (if edge.enable
      then { extra_records_path = "/etc/headscale/extra-records.json"; }
      else { extra_records = [ ]; });
    unix_socket = "/var/run/headscale/headscale.sock";
    unix_socket_permission = "0770";
    logtail.enabled = false;
    randomize_client_port = false;
  };
  configFile = (pkgs.formats.yaml { }).generate "headscale-config.yaml" settings;
in {
  options.headscaleConfig = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    default = configFile;
    description = "headscale's generated config.yaml (see managedConfig above).";
  };

  config = {
    systemd.services.podman-network-headscale = {
      description = "Create headscale Podman network";
      wantedBy = [ "multi-user.target" ];
      before = [
        "podman-headscale.service"
        "podman-headplane.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.podman}/bin/podman network exists headscale || \
        ${pkgs.podman}/bin/podman network create headscale
      '';
    };

    virtualisation.oci-containers.containers."headscale" = {
      autoStart = true;
      image = "docker.io/headscale/headscale:v0.25.1";
      volumes = [
        "/services/headscale/config:/etc/headscale"
        "/services/headscale/data:/var/lib/headscale"
      ] ++ lib.optionals edge.enable [
        "${extraRecords}:/etc/headscale/extra-records.json:ro"
      ] ++ lib.optionals managedConfig [
        "${configFile}:/etc/headscale/config.yaml:ro"
      ];
      ports = [
        # STUN for the embedded DERP. With edge.enable, 3478 belongs to coturn
        # (forwarded by the relay), so STUN moves to 3479; config.yaml's
        # derp.server.stun_listen_addr must say 0.0.0.0:3479 to match.
        # /udp: STUN is UDP; without it podman publishes TCP only (it did, so
        # this STUN was unreachable until 2026-11-28).
        (if edge.enable then "0.0.0.0:3479:3479/udp" else "0.0.0.0:3478:3478/udp")
        "127.0.0.1:8080:8080"
      ];
      cmd = [ "serve" ];
      extraOptions = [
        "--network=headscale"
      ];
    };

    virtualisation.oci-containers.containers."headplane" = {
      autoStart = true;
      image = "ghcr.io/tale/headplane:0.5.10";
      volumes = [
        "/services/headplane/config.yaml:/etc/headplane/config.yaml"
        # This should match headscale.config_path in your config.yaml
        (if managedConfig
          then "${configFile}:/etc/headscale/config.yaml:ro"
          else "/services/headscale/config/config.yaml:/etc/headscale/config.yaml")
        # Headplane stores its data in this directory
        "/services/headplane/data:/var/lib/headplane"
        # Mount docker socket to use docker integration
        # "/var/run/podman/podman.sock:/var/run/docker.sock:ro"
      ];
      ports = [ "127.0.0.1:3000:3000" ];
      extraOptions = [
        "--network=headscale"
      ];
    };
  };
}
