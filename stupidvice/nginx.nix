# HTTPS for ntfy, under the box's own name (meta.publicName). The certificate
# comes by DNS-01 through Porkbun, so no port 80 is needed.
{ config, ... }:
let
  meta = import ./meta.nix;
in {
  sops.secrets."porkbun-api-key" = { };
  sops.secrets."porkbun-secret-api-key" = { };
  sops.templates."porkbun-credentials".content = ''
    PORKBUN_API_KEY=${config.sops.placeholder."porkbun-api-key"}
    PORKBUN_SECRET_API_KEY=${config.sops.placeholder."porkbun-secret-api-key"}
  '';

  security.acme = {
    acceptTerms = true;
    # No contact address: Let's Encrypt no longer sends expiry mail, and
    # gatus on wheatley watches this certificate's expiry.
    certs.${meta.publicName} = {
      dnsProvider = "porkbun";
      environmentFile = config.sops.templates."porkbun-credentials".path;
      group = "nginx";
    };
  };

  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    recommendedProxySettings = true;
    virtualHosts = {
      # Anything else that finds this address gets nothing.
      "_" = {
        default = true;
        onlySSL = true;
        useACMEHost = meta.publicName;
        locations."/".return = "444";
      };
      ${meta.publicName} = {
        onlySSL = true;
        useACMEHost = meta.publicName;
        locations."/robots.txt".return = ''200 "User-agent: *\nDisallow: /\n"'';
        locations."/" = {
          proxyPass = "http://127.0.0.1:2586";
          proxyWebsockets = true;
          extraConfig = ''
            # ntfy holds long-lived streaming connections.
            proxy_read_timeout 3m;
            proxy_send_timeout 3m;
            proxy_buffering off;
            proxy_request_buffering off;
          '';
        };
      };
    };
  };

  networking.firewall.allowedTCPPorts = [ 443 ];
}
