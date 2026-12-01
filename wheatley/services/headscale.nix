{ config, pkgs, lib, self, edge, ... }:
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
# Rolling back to the containers: headscale refuses to downgrade its
# database, so roll back the snapshot headscale-upgrade-path took
# (zfs list -t snapshot | grep pre-headscale) as well as this file.
let
  # Every name the gateway serves, pointed at bastion's tailnet address, so
  # tailnet devices reach the sites directly instead of via the relay.
  gatewayVhosts = self.nixosConfigurations.gateway.config.services.nginx.virtualHosts;
  extraRecords = pkgs.writeText "headscale-extra-records.json" (builtins.toJSON ((map
    (name: { inherit name; type = "A"; value = edge.tunnel.home.tailnetIp; })
    (lib.filter (n: n != "_" && !(lib.hasInfix "*" n)) (lib.attrNames gatewayVhosts)))
    # bastion's initrd on its unlock tunnel (ssh -J wheatley root@bastion-unlock).
    ++ [{ name = "bastion-unlock.whimsy.ts"; type = "A"; value = edge.tunnel.initrd.ip; }]));

  stunPort = if edge.enable then 3479 else 3478;

  # Shared by the native service and the one-time upgrade containers below.
  # No ACL policy (path ""): every node may reach every other.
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

  # headscale only upgrades one minor version at a time (0.29 refuses to skip
  # any; 0.28 dropped the migrations from before 0.25). The database was
  # 0.25.1's, so 0.26.1, 0.27.1 and 0.28.0 each run once on it, in a
  # container, until they report healthy (their migrations done); the native
  # 0.29 takes it from 0.28. Changelog checked 2026-11-30: no ACL policy, so
  # 0.26's policy v2 needs nothing; config as above suits every step.
  upgradeSteps = [ "0.26.1" "0.27.1" "0.28.0" ];
  upgradeConfig = (pkgs.formats.yaml { }).generate "headscale-upgrade-config.yaml" (settings // {
    # The spellings before 0.29.
    ephemeral_node_inactivity_timeout = "30m";
    policy = { mode = "file"; path = ""; };
    listen_addr = "127.0.0.1:8080";
    unix_socket = "/var/run/headscale/headscale.sock";
    unix_socket_permission = "0770";
  });
  dataDir = "/services/headscale/data";
in {
  services.headscale = {
    enable = true;
    address = "127.0.0.1"; # nginx in front
    port = 8080;
    settings = settings // {
      node.ephemeral.inactivity_timeout = "30m";
      policy.mode = "file"; # no path: no ACL policy, every node may reach every other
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

  # STUN for the embedded DERP (podman used to open it for the container).
  networking.firewall.allowedUDPPorts = [ stunPort ];

  systemd.services.headscale-upgrade-path = {
    description = "Bring headscale's database up to 0.28, one version at a time";
    wantedBy = [ "headscale.service" ];
    before = [ "headscale.service" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ dataDir ];
    path = [ pkgs.podman pkgs.coreutils pkgs.gnugrep pkgs.util-linux config.boot.zfs.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "20min";
    };
    script = ''
      set -euo pipefail
      marker=${dataDir}/.upgrade-path
      [ -f ${dataDir}/db.sqlite ] || { echo "no database yet, nothing to upgrade"; exit 0; }
      done_to=$(cat "$marker" 2>/dev/null || echo 0.25.1)
      newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }

      snapped=0
      for v in ${lib.concatStringsSep " " upgradeSteps}; do
        newer "$v" "$done_to" || continue
        if [ "$snapped" = 0 ]; then
          ds=$(findmnt -n -o SOURCE --target ${dataDir})
          zfs snapshot "$ds@pre-headscale-$v-$(date +%Y%m%d-%H%M%S)"
          snapped=1
        fi
        echo "migrating the database with headscale $v"
        podman rm -f headscale-upgrade >/dev/null 2>&1 || true
        podman run -d --name headscale-upgrade \
          -v ${dataDir}:/var/lib/headscale \
          -v ${upgradeConfig}:/etc/headscale/config.yaml:ro \
          ${lib.optionalString edge.enable "-v ${extraRecords}:${extraRecords}:ro"} \
          docker.io/headscale/headscale:v$v serve
        ok=0
        for _ in $(seq 120); do
          if podman exec headscale-upgrade headscale nodes list >/dev/null 2>&1; then ok=1; break; fi
          podman inspect -f '{{.State.Running}}' headscale-upgrade | grep -q true || break
          sleep 2
        done
        podman logs --tail 20 headscale-upgrade || true
        podman stop -t 30 headscale-upgrade >/dev/null || true
        podman rm -f headscale-upgrade >/dev/null || true
        [ "$ok" = 1 ] || { echo "headscale $v did not come up; database left at $done_to"; exit 1; }
        echo "$v" > "$marker"
        done_to=$v
      done
      echo "database at $done_to"
    '';
  };
}
