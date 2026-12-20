{ config, lib, pkgs, vmName, mkVMNetworking, observability, edge, ... }:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  publicHyperdxEnabled = observability.public.enabled;
  hyperdxPublicHost = observability.public.host;
  hyperdxUpstream = "http://${observability.vm.ip}:${toString observability.ports.hyperdx}";

  # Tunnel addresses of the edge relays (edge.nix): the primary, and the
  # standby once it is on.
  relayIps = [ edge.tunnel.relay.ip ]
    ++ lib.optional edge.standby.enable edge.standby.tunnel.relay.ip;

  # Generate networking from registry data
  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };

  restrictiveRobotsTxt = {
    return = ''
      200 "User-agent: *
      Disallow: /"'';
    extraConfig = ''
      add_header Content-Type text/plain;
    '';
  };

  blogRobotsTxt = {
    return = ''
      200 "User-agent: *
      Allow: /
      Sitemap: https://blog.bspwr.com/sitemap.xml"'';
    extraConfig = ''
      add_header Content-Type text/plain;
    '';
  };

  defaultAnubisBotPolicy = {
    bots = [
      {
        name = "cloudflare-workers";
        headers_regex = { CF-Worker = ".*"; };
        action = "DENY";
      }
      {
        name = "well-known";
        path_regex = "^/.well-known/.*$";
        action = "ALLOW";
      }
      {
        name = "favicon";
        path_regex = "^/favicon.ico$";
        action = "ALLOW";
      }
      {
        name = "robots-txt";
        path_regex = "^/robots.txt$";
        action = "ALLOW";
      }
      {
        name = "generic-browser";
        user_agent_regex = "Mozilla";
        action = "CHALLENGE";
      }
      {
        name = "generic-bot-catchall";
        user_agent_regex = "(?i:bot|crawler)";
        action = "CHALLENGE";
        challenge = {
          difficulty = 15;
          report_as = 5;
          algorithm = "slow";
        };
      }
    ];
  };

  defaultAnubisSettings = {
    BIND_NETWORK = "tcp";
    DIFFICULTY = 5;
    COOKIE_EXPIRATION_TIME = "24h";
  };

  mkAnubisInstance = settings: {
    settings = defaultAnubisSettings // settings;
    botPolicy = defaultAnubisBotPolicy;
  };
in {
  imports = [ ../../../modules/observability-nginx.nix ];

  # The relay routes by SNI from edge.domains; a vhost outside that list would
  # be unreachable through it.
  assertions = map (name: {
    assertion = config.services.nginx.virtualHosts ? ${name};
    message = "edge.tailnetOnly lists ${name}, which the gateway does not serve.";
  }) (edge.tailnetOnly.members ++ edge.tailnetOnly.viaNode)
  ++ map (name: {
    assertion = name == "_"
      || lib.any (d: name == d || lib.hasSuffix ".${d}" name) edge.domains;
    message = "gateway vhost ${name} is not covered by edge.domains (edge.nix).";
  }) (lib.attrNames config.services.nginx.virtualHosts);

  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix),
    # with its Nix store on a disk image instead of the virtiofs share. Plain
    # memory, the 1.5 + 1.5 GiB it had with hotplug.
    hypervisor = "firecracker";
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 1792;
    shares = [ ];
    vcpu = 2;
  };

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  # nginx structured access logging + agent fileLogs come from the shared
  # modules/observability-nginx.nix imported above.

  # Secrets via sops-nix. The age-key volume, defaultSopsFile
  # (secrets/bastion/gateway.yaml), useSystemdActivation and age.keyFile are all
  # wired by microvm-defaults.nix (gated on `sops = true` in vm-registry.nix).
  # Here we only declare the secrets and the rendered credentials file.
  sops = {
    secrets."porkbun-api-key" = { };
    secrets."porkbun-secret-api-key" = { };
    # ACME and porkbun-ddns want an EnvironmentFile with PORKBUN_* vars; render
    # one from the two secrets. systemd reads EnvironmentFile as root, so default
    # 0400 root ownership is fine.
    templates."porkbun-credentials".content = ''
      PORKBUN_API_KEY=${config.sops.placeholder."porkbun-api-key"}
      PORKBUN_SECRET_API_KEY=${config.sops.placeholder."porkbun-secret-api-key"}
    '';
  };

  # ACME for wildcard certificates only
  security.acme = {
    acceptTerms = true;
    defaults = {
      email = "whimbree@pm.me";
      dnsProvider = "porkbun";
      environmentFile = config.sops.templates."porkbun-credentials".path;
    };

    certs."bspwr.com" = {
      domain = "*.bspwr.com";
      extraDomainNames = [ "bspwr.com" ]; # Include bare domain too
      dnsProvider = "porkbun";
      environmentFile = config.sops.templates."porkbun-credentials".path;
      group = "nginx";
    };

    certs."bree.zip" = {
      domain = "*.bree.zip";
      extraDomainNames = [ "bree.zip" ]; # Include bare domain too
      dnsProvider = "porkbun";
      environmentFile = config.sops.templates."porkbun-credentials".path;
      group = "nginx";
    };

    certs."gaybottoms.org" = {
      domain = "*.gaybottoms.org";
      extraDomainNames = [ "gaybottoms.org" ]; # Include bare domain too
      dnsProvider = "porkbun";
      environmentFile = config.sops.templates."porkbun-credentials".path;
      group = "nginx";
    };
  };

  # Nginx configuration using wildcard cert
  services.nginx = {
    enable = true;

    # Explicitly set user (fixes ACME ownership detection)
    user = "nginx";
    group = "nginx";

    # TLS 1.3 only (its suites are fixed; no cipher list). OpenSSL prefers the
    # post-quantum hybrid X25519MLKEM768 whenever the client offers it.
    sslCiphers = null;
    sslProtocols = "TLSv1.3";

    appendHttpConfig = ''
      proxy_temp_path /var/cache/nginx/proxy_temp;
      # Never spool proxied responses to disk: large downloads (media,
      # files) stream with backpressure instead of being written and read
      # back, which cost tens of GB of SSD writes a day.
      proxy_max_temp_file_size 0;
      proxy_cache_path /var/cache/nginx/cache levels=1:2 keys_zone=cache:10m max_size=4g inactive=60m;
      limit_req_zone $binary_remote_addr zone=filebrowser_login:10m rate=5r/m;
    ''
    + lib.optionalString publicHyperdxEnabled ''
      limit_req_zone $binary_remote_addr zone=hyperdx_login:10m rate=10r/m;
    ''
    + ''
      # Who is asking: a tailnet device (the headscale policy admits only
      # admins and guests to bastion's 80/443), the observability node
      # passing its tailnet visitors through, or anyone else.
      # Keyed on the connection's own source, never the address the relay
      # claims in its PROXY header: relayed traffic arrives from the relay's
      # tunnel address and is always public, so a compromised relay cannot
      # pose as a tailnet device.
      geo $realip_remote_addr $tailnet_access {
        default public;
        100.64.0.0/10 member;
        ${observability.vm.ip} observability-node;
        # Nextcloud and Collabora call each other by their public names.
        ${(vmLib.getVM "nextcloud").ip} nextcloud-vm;
      }

      # Nextcloud outside the tailnet: share links and what their pages load,
      # nothing else (no login, no API, no sync). $uri is normalized, so
      # ../ tricks resolve before the match.
      map "$tailnet_access:$uri" $nextcloud_allowed {
        default 0;
        "~^(member|nextcloud-vm):" 1;
        "~^public:/(index\.php/)?s/[^/]+" 1;
        "~^public:/public\.php/" 1;
        "~^public:/(index\.php/)?apps/(files_sharing|richdocuments|viewer|theming|files_pdfviewer|text)/" 1;
        "~^public:/ocs/v2\.php/apps/(files_sharing|richdocuments|text|theming)/" 1;
        "~^public:/(index\.php/)?core/preview" 1;
        "~^public:/(index\.php/)?(css|js)/" 1;
        "~^public:/(index\.php/)?csrftoken$" 1;
        "~^public:/(core|dist|apps|custom_apps|themes|resources)/[^?]+\.(js|mjs|css|map|svg|png|jpg|gif|ico|webp|woff2?|ttf|json|wasm)$" 1;
        "~^public:/favicon\.ico$" 1;
      }

      # Collabora outside the tailnet: the editor that share links open, not
      # its admin console, metrics, discovery or conversion API.
      map "$tailnet_access:$uri" $collabora_denied {
        default 0;
        "~^public:/browser/[^/]+/admin" 1;
        "~^public:/(cool|lool)/(adminws|convert-to|getMetrics)" 1;
        "~^public:/hosting/(discovery|capabilities)" 1;
        "~^public:/loleaflet" 1;
      }

      map $host $x_robots_tag {
        default        "noindex, nofollow";
        "blog.bspwr.com" "";
        "bree.zip"       "";
      }

      # Security headers for all sites
      add_header Strict-Transport-Security "max-age=15552000; includeSubDomains" always;
      # HTTP/3 on the same port, over UDP (every site but those on their
      # own port, which browsers then simply don't upgrade).
      add_header Alt-Svc 'h3=":443"; ma=86400' always;
      add_header X-Robots-Tag $x_robots_tag always;

      # Hide backend's X-Robots-Tag to avoid duplicates
      proxy_hide_header X-Robots-Tag;
    '';

    # 443: direct TLS (LAN, other VMs). proxyPort: TLS relayed by the public
    # edge, with the real client address in a PROXY protocol header.
    defaultListen = lib.mkIf edge.enable [
      { addr = "0.0.0.0"; port = 80; ssl = false; }
      { addr = "0.0.0.0"; port = 443; ssl = true; }
      { addr = "0.0.0.0"; port = edge.gateway.proxyPort; ssl = true; proxyProtocol = true; }
    ];

    clientMaxBodySize = "100M"; # Reasonable file size limit
    commonHttpConfig = ''
      # The observability node passes its tailnet visitors' addresses (PROXY
      # protocol, viaNodePort). Logs and rate limits only: access is decided
      # by the connection's own source ($realip_remote_addr), never by this.
      set_real_ip_from ${observability.vm.ip};
    '' + lib.optionalString edge.enable ''
      # Trust client addresses only from the relay's tunnel address.
      ${lib.concatMapStringsSep "\n" (ip: "set_real_ip_from ${ip};") relayIps}
      real_ip_header proxy_protocol;
      # Never leak proxyPort into redirects.
      port_in_redirect off;
    '' + ''
      # Reasonable timeouts for typical web traffic
      proxy_connect_timeout 60s;
      proxy_send_timeout 300s;
      proxy_read_timeout 300s;
      client_body_timeout 60s;
      client_header_timeout 60s;
      send_timeout 300s;
      # Short enough that a browser which just joined the tailnet soon opens
      # a new connection (over the tailnet) instead of reusing its public one.
      keepalive_timeout 10s;

      # Standard buffering settings (efficient for most content)
      client_body_buffer_size 128k;
      proxy_buffering on;           # ON for most traffic
      proxy_request_buffering on;   # ON for most traffic

      # Standard proxy buffer sizes
      proxy_buffer_size 4k;
      proxy_buffers 8 4k;
      proxy_busy_buffers_size 8k;
    '';

    virtualHosts = lib.mapAttrs (
      _name: vhost:
      # Deny dotfile probes (.env, .git, .aws, ...) on every vhost so scanners
      # get a flat 404 instead of a proxied SPA's index.html. ACME here is
      # DNS-01, and /.well-known stays reachable for legitimate uses, as does
      # /.within.website/, where Anubis serves its challenge assets and API.
      vhost
      // {
        # HTTP/3 (QUIC) wherever the site uses the shared listeners.
        quic = !(vhost ? listen);
        extraConfig = (vhost.extraConfig or "")
          + lib.optionalString (lib.elem _name edge.tailnetOnly.members) ''
            if ($tailnet_access = public) { return 444; }
          ''
          + lib.optionalString (lib.elem _name edge.tailnetOnly.viaNode) ''
            if ($tailnet_access != observability-node) { return 444; }
          '';
        locations = (vhost.locations or { }) // {
          "~ /\\.(?!well-known|within\\.website/)".return = "404";
        };
      }
    ) ({
      # Default catch-all server
      "_" = {
        default = true;
        # QUIC: one listener per address carries reuseport.
        reuseport = true;
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = { return = "404"; };
      };

      # All subdomains use the same wildcard cert
      "deluge.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.1:8112"; # Deluge web UI port
          proxyWebsockets = true; # Important for deluge web UI
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Deluge-specific headers
            proxy_set_header X-Deluge-Base "/";
          '';
        };
      };

      "prowlarr.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.1:9696"; # Prowlarr web UI port
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "sonarr.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.1:8989"; # Sonarr web UI port
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "radarr.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.1:7878"; # Radarr web UI port
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "lidarr.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.1:8686"; # Lidarr web UI port
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      # "jellyseerr.bspwr.com" = {
      #   useACMEHost = "bspwr.com";
      #   forceSSL = true;
      #   locations."/robots.txt" = restrictiveRobotsTxt;
      #   locations."/" = {
      #     proxyPass = "http://10.0.1.1:5055"; # Jellyseerr web UI port
      #     proxyWebsockets = true;
      #     extraConfig = ''
      #       proxy_set_header Host $host;
      #       proxy_set_header X-Real-IP $remote_addr;
      #       proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      #       proxy_set_header X-Forwarded-Proto $scheme;
      #     '';
      #   };
      # };

      "jellyfin.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.2.1:8096"; # Jellyfin web UI port
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "music.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.2.4:4533";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      # Tailnet members get Immich; everyone else Immich Public Proxy in the
      # same VM, which serves shared links (/share/..., /s/...) and nothing
      # else. Same links work for both.
      "immich.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        extraConfig = ''
          if ($tailnet_access = public) { rewrite ^(.*)$ /__public$1 last; }
        '';
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."^~ /__public/" = {
          proxyPass = "http://10.0.3.1:3000/";
          extraConfig = ''
            internal;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
        locations."/" = {
          proxyPass = "http://10.0.3.1:2283"; # Immich web UI port
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;

            # Set reasonable file size limit
            client_max_body_size 100G;

            # Optimize buffering for large file operations
            client_body_buffer_size 10M;
            proxy_buffering off;
            proxy_request_buffering off;

            # Increase proxy buffer sizes for large responses
            proxy_buffer_size 128k;
            proxy_buffers 4 256k;
            proxy_busy_buffers_size 256k;
          '';
        };
      };

      # Nextcloud services
      "nextcloud.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        extraConfig = ''
          if ($nextcloud_allowed = 0) { return 404; }
        '';
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/push/" = {
          proxyPass = "http://10.0.3.2:7867";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
        locations."/" = {
          proxyPass = "http://10.0.3.2:8080";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;

            # Set reasonable file size limit
            client_max_body_size 100G;

            # Optimize buffering for large file operations
            client_body_buffer_size 10M;
            proxy_buffering off;
            proxy_request_buffering off;

            # Increase proxy buffer sizes for large responses
            proxy_buffer_size 128k;
            proxy_buffers 4 256k;
            proxy_busy_buffers_size 256k;
          '';
        };
      };

      "collabora.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        extraConfig = ''
          if ($collabora_denied) { return 404; }
        '';
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.3.2:9980";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Collabora-specific settings
            proxy_buffering off;
            proxy_request_buffering off;
          '';
        };
      };

      "blog.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = blogRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.3:80";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      # Forgejo git forge (VM 10.0.3.8). Git SSH doesn't go through nginx —
      # it's DNATed on bastion (forward-forgejo-ssh): git.bspwr.com:2222 → VM.
      # Internal gatus on the bastion host (bastion/gatus.nix), tailnet only.
      "status.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.0.0:8085";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "git.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.3.8:3000";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Large pushes / LFS uploads over HTTPS
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;
            client_max_body_size 5G;
            proxy_buffering off;
            proxy_request_buffering off;
          '';
        };
      };

      "bree.zip" = {
        useACMEHost = "bree.zip";
        forceSSL = true;
        locations."/robots.txt" = blogRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.3:80";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "media.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/api/auth/login" = {
          proxyPass = "http://10.0.2.2:8080";
          extraConfig = ''
            limit_req zone=filebrowser_login burst=5 nodelay;
            limit_req_status 429;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
        locations."/" = {
          proxyPass = "http://10.0.2.2:8080";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;

            # Set reasonable file size limit
            client_max_body_size 100G;

            # Optimize buffering for large file operations
            client_body_buffer_size 10M;
            proxy_buffering off;
            proxy_request_buffering off;

            # Increase proxy buffer sizes for large responses
            proxy_buffer_size 128k;
            proxy_buffers 4 256k;
            proxy_busy_buffers_size 256k;
          '';
        };
      };

      "media-dc.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          # Selkies' HTTP listener is safe on the private VM network; public
          # traffic is HTTPS here at the gateway. Authentication is provided
          # by the container's SOPS-backed CUSTOM_USER/PASSWORD pair.
          proxyPass = "http://10.0.2.2:3000";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            proxy_buffering off;
            proxy_request_buffering off;
            proxy_send_timeout 86400s;
            proxy_read_timeout 86400s;
            send_timeout 86400s;
          '';
        };
      };

      "files-webdav.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.3.5:8090";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "files.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.3.5:8080";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;

            # Set reasonable file size limit
            client_max_body_size 100G;

            # Optimize buffering for large file operations
            client_body_buffer_size 10M;
            proxy_buffering off;
            proxy_request_buffering off;

            # Increase proxy buffer sizes for large responses
            proxy_buffer_size 128k;
            proxy_buffers 4 256k;
            proxy_busy_buffers_size 256k;
          '';
        };
      };

      "alex-duplicati.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.3.6:8080";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;

            # Set reasonable file size limit
            client_max_body_size 100G;

            # Optimize buffering for large file operations
            client_body_buffer_size 10M;
            proxy_buffering off;
            proxy_request_buffering off;

            # Increase proxy buffer sizes for large responses
            proxy_buffer_size 128k;
            proxy_buffers 4 256k;
            proxy_busy_buffers_size 256k;
          '';
        };
      };

      "metube.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.4:8081";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 3600s;
            proxy_read_timeout 3600s;
            client_body_timeout 3600s;
            send_timeout 3600s;

            # Set reasonable file size limit
            client_max_body_size 100G;

            # Optimize buffering for large file operations
            client_body_buffer_size 10M;
            proxy_buffering off;
            proxy_request_buffering off;

            # Increase proxy buffer sizes for large responses
            proxy_buffer_size 128k;
            proxy_buffers 4 256k;
            proxy_busy_buffers_size 256k;
          '';
        };
      };

      "redlib.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://localhost:7676";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "invidious.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://localhost:3000"; # through anubis
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "slskd.bspwr.com" = {
        useACMEHost = "bspwr.com";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        # The web UI polls this every few seconds for ~3.5 MB; logging each
        # poll filled /var/log (7.8G) by 2026-10-21.
        locations."/api/v0/transfers/" = {
          proxyPass = "http://10.0.1.4:5030";
          extraConfig = ''
            access_log off;
            proxy_buffering off;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
        locations."/" = {
          proxyPass = "http://10.0.1.4:5030";
          proxyWebsockets = true;
          extraConfig = ''
            # Big JSON answers to the web UI's polling: stream them instead of
            # spilling each to a temp file (and a warning in error.log).
            proxy_buffering off;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      "chat.gaybottoms.org" = {
        useACMEHost = "gaybottoms.org";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.3.7:8080";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Increase timeouts for large file operations
            proxy_send_timeout 360s;
            proxy_read_timeout 360s;
            client_body_timeout 360s;
            send_timeout 360s;

            # Set reasonable file size limit
            # Allow large Fluxer attachments
            client_max_body_size 10G;

            # Disable buffering for WebSocket/real-time traffic
            proxy_buffering off;
            proxy_request_buffering off;
          '';
        };
      };

      "gaybottoms.org" = {
        useACMEHost = "gaybottoms.org";
        forceSSL = true;
        locations."/" = {
          return = "301 https://chat.gaybottoms.org$request_uri";
        };
      };

      "lk.gaybottoms.org" = {
        useACMEHost = "gaybottoms.org";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://10.0.1.5:7880";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # Disable buffering for WebSocket/real-time traffic
            proxy_buffering off;
            proxy_request_buffering off;
          '';
        };
      };

      # Add more services here - all using the same wildcard cert
    }
    // lib.optionalAttrs publicHyperdxEnabled {
      "${hyperdxPublicHost}" = {
        useACMEHost = observability.public.domain;
        # Only on the observability node's port; nothing else serves it.
        listen = [{ addr = "0.0.0.0"; port = edge.gateway.viaNodePort; ssl = true; proxyProtocol = true; }];
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;

        # Registration is private-bootstrap only. Keep a gateway-side denial in
        # addition to HyperDX's one-team registration guard. Prefix match so
        # trailing-slash or suffix variants cannot slip through to the proxy.
        locations."^~ /api/register" = {
          return = "403";
        };

        locations."= /api/login/password" = {
          proxyPass = hyperdxUpstream;
          proxyWebsockets = true;
          extraConfig = ''
            limit_req zone=hyperdx_login burst=5 nodelay;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };

        locations."/" = {
          proxyPass = hyperdxUpstream;
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering off;
          '';
        };
      };
    });
  };

  services.anubis.instances = {
    redlib = mkAnubisInstance {
      TARGET = "http://10.0.1.4:7676";
      BIND = ":7676";
      REDIRECT_DOMAINS = "redlib.bspwr.com";
    };
    invidious = mkAnubisInstance {
      TARGET = "http://10.0.1.4:3000";
      BIND = ":3000";
      REDIRECT_DOMAINS = "invidious.bspwr.com";
    };
  };

  # nginx logs: the NixOS default (weekly, newest rotation left uncompressed)
  # let /var/log (7.8G) fill up by 2026-10-21. Rotate daily or past 200M
  # (logrotate runs hourly), compress right away, keep two weeks.
  services.logrotate.settings.nginx = {
    frequency = "daily";
    maxsize = "200M";
    rotate = 14;
    compress = true;
    delaycompress = false;
  };

  # Dynamic DNS updater service
  systemd.services.porkbun-ddns = {
    description = "Update Porkbun DNS records with current public IP";
    after = [ "network-online.target" "sops-install-secrets.service" ];
    wants = [ "network-online.target" ];
    requires = [ "sops-install-secrets.service" ];
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = config.sops.templates."porkbun-credentials".path;
    };
    script = ''
      set -euo pipefail

      DOMAINS=("bspwr.com" "bree.zip" "gaybottoms.org")
      RECORDS=("" "*")

      get_public_ip() {
        ${pkgs.dnsutils}/bin/dig +short myip.opendns.com @resolver1.opendns.com 2>/dev/null | ${pkgs.coreutils}/bin/tr -d '[:space:]' || \
        ${pkgs.curl}/bin/curl -sf --max-time 5 https://icanhazip.com | ${pkgs.coreutils}/bin/tr -d '[:space:]' || \
        ${pkgs.curl}/bin/curl -sf --max-time 5 https://ifconfig.me | ${pkgs.coreutils}/bin/tr -d '[:space:]' || \
        { echo "Failed to fetch public IP" >&2; return 1; }
      }

      ${if edge.live && edge.standby.enable then ''
        # edge.live with a standby relay: publish whichever relay is up
        # (bastion/lib/edge-active-relay.nix, the same check bastion steers
        # the VMs' traffic by), never the house. Its address comes from its
        # name; if that fails, the IP check below fails the run.
        ACTIVE=$(${import ../../lib/edge-active-relay.nix { inherit pkgs edge; }} /run/edge-failover)
        if [ "$ACTIVE" = standby ]; then RELAY=${edge.standby.hostname}; else RELAY=${edge.relay.hostname}; fi
        echo "Active relay: $ACTIVE ($RELAY)"
        CURRENT_IP=$(${pkgs.dnsutils}/bin/dig +tls +tls-ca +tls-hostname=cloudflare-dns.com +short "$RELAY" A @1.1.1.1 2>/dev/null | ${pkgs.coreutils}/bin/tail -n1 | ${pkgs.coreutils}/bin/tr -d '[:space:]')
      '' else if edge.live then ''
        # edge.live: publish the relay, never the house (edge.nix). Its
        # address comes from its name; if that fails, the IP check below
        # fails the run and nothing is published.
        CURRENT_IP=$(${pkgs.dnsutils}/bin/dig +tls +tls-ca +tls-hostname=cloudflare-dns.com +short ${edge.relay.hostname} A @1.1.1.1 2>/dev/null | ${pkgs.coreutils}/bin/tail -n1 | ${pkgs.coreutils}/bin/tr -d '[:space:]')
      '' else ''
        CURRENT_IP=$(get_public_ip)
      ''}

      if [[ ! "$CURRENT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "Invalid IP address: $CURRENT_IP" >&2
        exit 1
      fi

      echo "Current IP: $CURRENT_IP"

      failed=0
      updated=0

      for domain in "''${DOMAINS[@]}"; do
        for record in "''${RECORDS[@]}"; do
          if [[ -z "$record" ]]; then
            label="$domain"
            fqdn="$domain"
          else
            label="$record.$domain"
            fqdn="$record.$domain"
          fi

          dns_ip=$(${pkgs.dnsutils}/bin/dig +tls +tls-ca +tls-hostname=cloudflare-dns.com +short "$fqdn" A @1.1.1.1 2>/dev/null | ${pkgs.coreutils}/bin/tail -n1)
          if [[ "$dns_ip" == "$CURRENT_IP" ]]; then
            echo "$label already correct"
            continue
          fi

          echo "Updating $label ($dns_ip -> $CURRENT_IP)"

          response=$(${pkgs.curl}/bin/curl -s --max-time 10 \
            -X POST "https://api.porkbun.com/api/json/v3/dns/editByNameType/$domain/A/$record" \
            -H "Content-Type: application/json" \
            -d "{
              \"apikey\": \"$PORKBUN_API_KEY\",
              \"secretapikey\": \"$PORKBUN_SECRET_API_KEY\",
              \"content\": \"$CURRENT_IP\",
              \"ttl\": \"60\"
            }")

          if [[ -z "$response" ]]; then
            echo "No response from Porkbun API for $label" >&2
            failed=1
            continue
          fi

          status=$(echo "$response" | ${pkgs.jq}/bin/jq -r '.status // "error"' 2>/dev/null) || status="error"

          if [[ "$status" != "SUCCESS" ]]; then
            echo "Failed to update $label: $response" >&2
            failed=1
            continue
          fi

          echo "Successfully updated $label"
          updated=$((updated + 1))
        done
      done

      if [[ $failed -eq 1 ]]; then
        echo "Some DNS updates failed (updated $updated records)" >&2
        exit 1
      fi

      if [[ $updated -gt 0 ]]; then
        echo "Updated $updated records to $CURRENT_IP"
      else
        echo "All records already correct ($CURRENT_IP)"
      fi
    '';
  };

  systemd.timers.porkbun-ddns = {
    description = "Run DDNS updater every 30 seconds";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1s";
      OnUnitInactiveSec = "30s";
      AccuracySec = "5s";
    };
  };

  # Persistent storage for ACME certificates via microvm volume
  microvm.volumes = [
    {
      image = "acme-certs.img";
      mountPoint = "/var/lib/acme";
      size = 1024; # 1GB should be plenty for certificates
      fsType = "ext4";
      autoCreate = true;
    }
    {
      image = "nginx-cache.img"; # Add this
      mountPoint = "/var/cache/nginx";
      size = 1024 * 10; # 10GB for proxy temp files
      fsType = "ext4";
      autoCreate = true;
    }
  ];

  systemd.tmpfiles.rules = [
    "d /var/log/nginx 0750 nginx nginx -"
    "f /var/log/nginx/access.log 0640 nginx nginx -"
    "f /var/log/nginx/error.log 0640 nginx nginx -"
  ];

  # SSH, HTTP, HTTPS
  networking.firewall = {
    allowedTCPPorts = [ 22 80 443 ];
    allowedUDPPorts = [ 443 ]; # HTTP/3
    # PROXY protocol listener: the edge relays only.
    extraInputRules = lib.optionalString edge.enable ''
      ip saddr { ${lib.concatStringsSep ", " relayIps} } tcp dport ${toString edge.gateway.proxyPort} accept comment "PROXY protocol: the edge relays"
    '' + ''
      ip saddr ${observability.vm.ip} tcp dport ${toString edge.gateway.viaNodePort} accept comment "PROXY protocol: the observability node"
    '';
  };
}
