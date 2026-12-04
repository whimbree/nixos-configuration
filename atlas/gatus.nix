# Watches wheatley from outside, and alerts through this box's own ntfy
# (ntfy.nix): when wheatley is down, its gatus and ntfy are down with it and
# nothing else would say so. wheatley's gatus watches this box in return
# (wheatley/services/gatus.nix). The sites themselves stay wheatley's job;
# here only the relay path is checked, with one site per domain.
{ config, lib, self, ... }:
let
  interval = "60s";
  alerts = [{ type = "ntfy"; }];
  # Public DNS, not MagicDNS: on the tailnet, the sites' names resolve to
  # bastion (headscale extra_records), which isn't the visitors' path.
  public = { client.dns-resolver = "tcp://127.0.0.53:53"; }; # resolved: Cloudflare over TLS

  https = group: name: url: conditions: public // {
    inherit name group url interval alerts conditions;
  };
  healthy = [ "[CONNECTED] == true" "[STATUS] == 200" "[CERTIFICATE_EXPIRATION] > 168h" ];
  # Behind their own logins, so anything short of a server error is fine.
  served = [ "[CONNECTED] == true" "[STATUS] < 500" "[CERTIFICATE_EXPIRATION] > 168h" ];

  wheatleyIp = "100.64.0.3";
in {
  sops.templates."gatus-env".content = ''
    NTFY_TOKEN=${config.sops.placeholder."ntfy-gatus-token"}
  '';

  services.gatus = {
    enable = true;
    environmentFile = config.sops.templates."gatus-env".path;
    settings = {
      web = { address = "127.0.0.1"; port = 8085; };
      storage = { type = "sqlite"; path = "/var/lib/gatus/data.db"; };

      alerting.ntfy = {
        # Over localhost, so alerts don't depend on nginx or DNS.
        url = "http://127.0.0.1:2586";
        topic = "monitoring";
        token = "\${NTFY_TOKEN}";
        priority = 4;
        default-alert = {
          failure-threshold = 3;
          success-threshold = 2;
          send-on-resolved = true;
        };
      };

      endpoints = [
        {
          name = "wheatley";
          group = "wheatley";
          url = "icmp://${wheatleyIp}";
          inherit interval alerts;
          conditions = [ "[CONNECTED] == true" ];
        }
        (https "wheatley" "headscale" "https://headscale.whimsical.cloud/health" healthy)
        (https "wheatley" "ntfy" "https://ntfy.whimsical.cloud/v1/health" healthy)
        (https "wheatley" "status page" "https://status.whimsical.cloud" served)
        (https "relay" "git-ssh" "tcp://git.bspwr.com:22" [ "[CONNECTED] == true" ])
      ] ++ map (domain: https "relay" domain "https://${domain}" served) [
        "bspwr.com"
        "bree.zip"
        "chat.gaybottoms.org"
      ];
    };
  };

  # Static user, plain state directory on /services (persist.nix); see
  # wheatley/services/gatus.nix.
  users.users.gatus = { isSystemUser = true; group = "gatus"; };
  users.groups.gatus = { };
  systemd.services.gatus.serviceConfig.DynamicUser = lib.mkForce false;
}
