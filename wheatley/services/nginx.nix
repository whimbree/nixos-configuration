{ config, pkgs, lib, ... }:
let
  restrictiveRobotsTxt = {
    return = ''
      200 "User-agent: *
      Disallow: /"'';
    extraConfig = ''
      default_type text/plain;
    '';
  };
in {
  security.acme = {
    acceptTerms = true;
    defaults = {
      email = "whimbree@pm.me";
      dnsProvider = "porkbun";
      environmentFile = "/services/nginx/porkbun-credentials";
    };

    certs."whimsical.cloud" = {
      domain = "*.whimsical.cloud";
      extraDomainNames = [ "whimsical.cloud" ];
      dnsProvider = "porkbun";
      environmentFile = "/services/nginx/porkbun-credentials";
      group = "nginx";
    };
  };

  services.nginx = {
    enable = true;
    package = pkgs.nginxMainline;

    user = "nginx";
    group = "nginx";

    sslCiphers =
      "ECDHE-RSA-AES256-GCM-SHA512:DHE-RSA-AES256-GCM-SHA512:ECDHE-RSA-AES256-GCM-SHA384:DHE-RSA-AES256-GCM-SHA384";
    sslProtocols = "TLSv1.2 TLSv1.3";

    appendHttpConfig = ''
      # Security headers for all sites
      add_header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload" always;
      add_header X-Content-Type-Options "nosniff" always;
      add_header X-Frame-Options "DENY" always;
      add_header X-Robots-Tag "noindex, nofollow" always;
      add_header Referrer-Policy "strict-origin-when-cross-origin" always;

      # Hide backend headers to avoid duplicates
      proxy_hide_header X-Robots-Tag;
      proxy_hide_header X-Powered-By;
      proxy_hide_header Server;
    '';

    commonHttpConfig = ''
      proxy_connect_timeout 60s;
      proxy_send_timeout 300s;
      proxy_read_timeout 300s;
      client_body_timeout 60s;
      client_header_timeout 60s;
      send_timeout 300s;
      keepalive_timeout 65s;

      client_body_buffer_size 128k;
      proxy_buffering on;
      proxy_request_buffering on;

      proxy_buffer_size 4k;
      proxy_buffers 8 4k;
      proxy_busy_buffers_size 8k;

      # Websocket upgrade map
      map $http_upgrade $connection_upgrade {
        default upgrade;
        ""      close;
      }
    '';

    virtualHosts = {
      "_" = {
        default = true;
        useACMEHost = "whimsical.cloud";
        forceSSL = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = { return = "444"; };
      };

      "headscale.whimsical.cloud" = {
        useACMEHost = "whimsical.cloud";
        forceSSL = true;
        http2 = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://127.0.0.1:8080/";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_redirect http:// https://;
            proxy_buffering off;
          '';
        };
        # headplane is only on the tailnet now (headplane.whimsical.cloud below).
        locations."/admin/".return = "404";
      };

      # headplane, the admin UI for the whole tailnet, for tailnet devices only:
      # headscale's DNS resolves this name to wheatley's tailnet address
      # (services/headscale.nix), and anyone reaching it some other way, e.g.
      # by asking the public address for it, is refused. headscale itself stays
      # on headscale.whimsical.cloud, public: devices log in there from anywhere.
      "headplane.whimsical.cloud" = {
        useACMEHost = "whimsical.cloud";
        forceSSL = true;
        http2 = true;
        extraConfig = ''
          allow 100.64.0.0/10;
          allow fd7a:115c:a1e0::/48;
          deny all;
        '';
        locations."/".return = "302 /admin/";
        locations."/admin/" = {
          proxyPass = "http://127.0.0.1:3000";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_redirect http:// https://;
            proxy_buffering off;
          '';
        };
      };

      # Self-hosted push notifications (Gatus -> ntfy -> GrapheneOS app)
      "ntfy.whimsical.cloud" = {
        useACMEHost = "whimsical.cloud";
        forceSSL = true;
        http2 = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://127.0.0.1:2586";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            # ntfy holds long-lived streaming (SSE/WebSocket) connections.
            proxy_connect_timeout 3m;
            proxy_send_timeout 3m;
            proxy_read_timeout 3m;
            proxy_request_buffering off;
            proxy_buffering off;
            client_max_body_size 20m;
          '';
        };
      };

      # Gatus uptime status page
      "status.whimsical.cloud" = {
        useACMEHost = "whimsical.cloud";
        forceSSL = true;
        http2 = true;
        locations."/robots.txt" = restrictiveRobotsTxt;
        locations."/" = {
          proxyPass = "http://127.0.0.1:8085";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };
    };
  };
}
