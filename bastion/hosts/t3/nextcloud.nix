{ lib, pkgs, vmName, mkVMNetworking, ... }:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  # Generate networking from registry data
  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };

  # Version pinning - change these to update
  nextcloudVersion = "35.0.3-ls1@sha256:1c3cfb00eb8653e03042653065e848523edf177498b439fcfdddff5ecd355e1a";
  mariadbVersion = "latest@sha256:085736837a5a0a6d930433556c6ccb985544c11ee0f13c4bedb39679b4c7fcf4";
  redisVersion = "latest@sha256:3e3982fbc94dd878eaafd21c068aa8ed9f6246440676849cca46bf46f9c4012f";
  collaboraVersion = "latest@sha256:36f8dbf6b4dc82036972aa375aef827d39f0c7c836a3e2c3c7f1647ecf8b8895";
  notifyPushVersion = "latest@sha256:4e59ea8039d3a86ce4db8dec4d7fd88426cc52db333adef21f905bf2921f92a7";

  # Set to true to enable auto-updates
  enableAutoUpdate = false;

  # Nextcloud writes its application and audit streams only to JSON files.
  # Keep useful top-level fields, use the application message as the body, and
  # discard the raw URL and nested data map so query credentials and app-local
  # secret fields cannot leave the VM.
  nextcloudJsonLogOperators = [
    {
      type = "json_parser";
      parse_from = "body";
      parse_to = "attributes";
      on_error = "drop_quiet";
    }
    {
      type = "time_parser";
      parse_from = "attributes.time";
      layout_type = "gotime";
      layout = "2006-01-02T15:04:05Z07:00";
      on_error = "send_quiet";
    }
    {
      type = "move";
      from = "attributes.message";
      to = "body";
    }
    {
      type = "remove";
      field = "attributes.url";
    }
    {
      type = "remove";
      field = "attributes.data";
    }
  ];

  # The container's nginx uses the standard combined format. Parse only the
  # request path (never the query string or referrer), then replace the raw
  # line body with that sanitized path before export.
  nextcloudAccessLogOperators = [
    {
      type = "regex_parser";
      parse_from = "body";
      parse_to = "attributes";
      regex = ''^(?P<remote_addr>\S+) - \S+ \[(?P<time>[^\]]+)\] "(?P<method>\S+) (?P<path>[^?\s]+)(?:\?\S*)? (?P<protocol>[^"]+)" (?P<status>\d{3}) (?P<bytes>\d+) "[^"]*" "(?P<user_agent>[^"]*)"$'';
      on_error = "drop_quiet";
    }
    {
      type = "severity_parser";
      parse_from = "attributes.status";
      mapping = {
        info = [ "2xx" "3xx" ];
        warn = "4xx";
        error = "5xx";
      };
      on_error = "send_quiet";
    }
    {
      type = "time_parser";
      parse_from = "attributes.time";
      layout_type = "strptime";
      layout = "%d/%b/%Y:%H:%M:%S %z";
      on_error = "send_quiet";
    }
    {
      type = "copy";
      from = "attributes.path";
      to = "body";
    }
  ];
  # Nextcloud and Collabora call each other by their public names (discovery,
  # WOPI). Those resolve to the edge relay, so every document open went out to
  # wheatley and back, and a slow round trip failed it ("Document loading
  # failed", 2026-11-30). Inside this VM they go to the gateway directly: same
  # TLS sites, no Anubis on either, about 30 ms.
  gatewayIp = (vmLib.getVM "gateway").ip;
  internalNames = [ "nextcloud.bspwr.com" "collabora.bspwr.com" ];
  internalHosts = map (name: "--add-host=${name}:${gatewayIp}") internalNames;
in {
  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix).
    hypervisor = "firecracker";
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 3840;
    vcpu = 4;

    # /services/nextcloud (its database, config, caches) on a disk image
    # (scripts/vm-to-images), built from the old directory, which stays next
    # to it; the data, /ocean/services/nextcloud, over NFS (bastion/vm-nfs.nix), below.
    shares = [ ];

    volumes = [{
      image = "/services/nextcloud.img";
      mountPoint = "/services/nextcloud";
      label = "nextcloud-state";
      fsType = "ext4";
      size = 32768;
      autoCreate = false;
    } {
      image = "containers-cache.img";
      mountPoint = "/var/lib/containers";
      size = 1024 * 40; # 40GB cache
      fsType = "ext4";
      autoCreate = true;
    }];
  };

  homelab.nfsMounts.mounts."/ocean/services/nextcloud".export = "/ocean/services/nextcloud";

  networking.hosts.${gatewayIp} = internalNames;

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  virtualisation = {
    containers.enable = true;
    podman = {
      enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };
  };

  # A nightly logical dump of the database, next to its data directory on
  # ocean/services/nextcloud (over NFS; the database itself is on the VM's
  # disk image, so bastion couldn't see dumps there), so its snapshots and
  # megakill's copy carry it. The snapshots of the live data directory are only
  # crash-consistent; a dump also survives a data directory that MariaDB
  # won't open (corruption, a botched upgrade). Only the newest two are kept
  # here; the snapshots keep older ones. bastion's copy-freshness alerts if
  # the newest is over a day old. Restoring: docs/restore.md.
  systemd.services.nextcloud-db-dump = {
    description = "Dump Nextcloud's database";
    after = [ "podman-nextcloud-mariadb.service" ];
    requires = [ "podman-nextcloud-mariadb.service" ];
    path = [ pkgs.podman pkgs.zstd pkgs.coreutils pkgs.findutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      dir=/ocean/services/nextcloud/db-dumps
      install -d -m 0755 "$dir"
      out="$dir/nextcloud-$(date +%Y-%m-%dT%H%M).sql.zst"
      # --single-transaction: a consistent view without locking Nextcloud out.
      podman exec nextcloud-mariadb sh -c \
          'mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --triggers --databases nextcloud' \
        | zstd -q -T0 -10 -o "$out.partial"
      # A dump that ends without its completion line was cut short.
      zstd -dc "$out.partial" | tail -n 1 | grep -q '^-- Dump completed' \
        || { echo "error: dump incomplete"; rm -f "$out.partial"; exit 1; }
      chmod 0600 "$out.partial"
      mv "$out.partial" "$out"
      echo "wrote $out ($(du -h "$out" | cut -f1))"
      ls -1t "$dir"/nextcloud-*.sql.zst | tail -n +3 | xargs -r rm -f
    '';
  };
  systemd.timers.nextcloud-db-dump = {
    wantedBy = [ "timers.target" ];
    # Before 03:00's hourly snapshot.
    timerConfig = { OnCalendar = "*-*-* 02:40:00"; Persistent = true; };
  };

  systemd.services.podman-network-nextcloud = {
    description = "Create Nextcloud Podman network";
    wantedBy = [ "multi-user.target" ];
    before = [
      "podman-nextcloud.service"
      "podman-nextcloud-mariadb.service"
      "podman-nextcloud-redis.service"
      "podman-nextcloud-collabora.service"
      "podman-nextcloud-notify_push.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.podman}/bin/podman network exists nextcloud || \
      ${pkgs.podman}/bin/podman network create nextcloud
    '';
  };

  homelab.containerAutoUpdate.enable = enableAutoUpdate;

  # create fileshare user for services
  users.users.fileshare = {
    createHome = false;
    isSystemUser = true;
    group = "fileshare";
    uid = 1420;
  };
  users.groups.fileshare.gid = 1420;

  homelab.observabilityAgent = {
    supplementaryGroups = [ "fileshare" ];

    fileLogs = {
      nextcloud-app = {
        include = [ "/ocean/services/nextcloud/nextcloud.log" ];
        serviceName = "nextcloud";
        operators = nextcloudJsonLogOperators;
      };

      nextcloud-audit = {
        include = [ "/ocean/services/nextcloud/audit.log" ];
        serviceName = "nextcloud-audit";
        operators = nextcloudJsonLogOperators;
      };

      nextcloud-nginx-access = {
        include = [ "/services/nextcloud/config/log/nginx/access.log" ];
        serviceName = "nextcloud-nginx";
        operators = nextcloudAccessLogOperators;
      };
    };
  };

  virtualisation.oci-containers = {
    backend = "podman";
    containers = {
      nextcloud = {
        autoStart = true;
        image = "lscr.io/linuxserver/nextcloud:${nextcloudVersion}";
        volumes = [
          "/services/nextcloud/config:/config"
          "/ocean/services/nextcloud:/data"
        ];
        environment = {
          PUID = "1420";
          PGID = "1420";
          TZ = "America/New_York";
        };
        dependsOn = [ "nextcloud-mariadb" "nextcloud-redis" ];
        ports = [ "0.0.0.0:8080:80" ];
        extraOptions = [ "--network=nextcloud" ] ++ internalHosts
          ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };

      nextcloud-mariadb = {
        autoStart = true;
        image = "lscr.io/linuxserver/mariadb:${mariadbVersion}";
        volumes = [ "/services/nextcloud/mariadb:/config" ];
        environment = {
          PUID = "1420";
          PGID = "1420";
          TZ = "America/New_York";
          MYSQL_ROOT_PASSWORD = "password";
          MYSQL_DATABASE = "nextcloud";
          MYSQL_USER = "nextcloud";
          MYSQL_PASSWORD = "nextcloud";
        };
        extraOptions = [
          "--network=nextcloud"
          "--health-cmd=nc -zv localhost 3306 || exit 1"
          "--health-interval=10s"
          "--health-retries=30"
          "--health-timeout=10s"
          "--health-start-period=10s"
        ];
        # Don't auto-update database - too risky
      };

      nextcloud-redis = {
        autoStart = true;
        image = "docker.io/redis:${redisVersion}";
        volumes = [ "/services/nextcloud/redis:/data" ];
        environment = {
          PUID = "1420";
          PGID = "1420";
          TZ = "America/New_York";
        };
        cmd = [ "redis-server" "--requirepass" "nextcloud" ];
        extraOptions = [
          "--network=nextcloud"
          "--health-cmd=redis-cli -a nextcloud ping | grep PONG"
          "--health-interval=10s"
          "--health-retries=30"
          "--health-timeout=10s"
          "--health-start-period=10s"
        ] ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };

      nextcloud-collabora = {
        autoStart = true;
        image = "docker.io/collabora/code:${collaboraVersion}";
        environment = {
          extra_params = "--o:ssl.enable=false --o:ssl.termination=true";
        };
        ports = [ "0.0.0.0:9980:9980" ];
        extraOptions = [ "--network=nextcloud" ] ++ internalHosts
          ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };

      nextcloud-notify_push = {
        autoStart = true;
        image = "ghcr.io/whimbree/notify_push:${notifyPushVersion}";
        volumes = [
          "/services/nextcloud/config/www/nextcloud/config/config.php:/config.php:ro"
        ];
        cmd = [ "/notify_push" "/config.php" ];
        environment = {
          NEXTCLOUD_URL = "http://nextcloud";
          DATABASE_URL =
            "mysql://nextcloud:nextcloud@nextcloud-mariadb:3306/nextcloud?ssl-mode=DISABLED";
        };
        dependsOn = [ "nextcloud" "nextcloud-mariadb" ];
        ports = [ "0.0.0.0:7867:7867" ];
        extraOptions = [ "--network=nextcloud" ]
          ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };
    };
  };
}
