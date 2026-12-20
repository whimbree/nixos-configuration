# Internal status checks, run from inside the house: every service the
# gateway proxies, checked at its VM, and the tailnet address book against
# MagicDNS. wheatley's gatus checks the public side; this one sees what the
# relay must not reach. Alerts go to the same ntfy topic.
# Page: status.bspwr.com, tailnet only (edge.tailnetOnly.members).
{ config, lib, self, edge, ... }:
let
  interval = "1m";
  ntfyAlert = [{ type = "ntfy"; }];

  gatewayCfg = self.nixosConfigurations.gateway.config;
  anubis = gatewayCfg.services.anubis.instances;

  # Each gateway site's backend: its "/" proxyPass, or for Anubis-fronted
  # sites (proxyPass to localhost) the Anubis instance's target.
  backendOf = name: vh:
    let
      p = vh.locations."/".proxyPass or null;
      instance = lib.head (lib.splitString "." name);
    in
    if p == null then null
    else if lib.hasPrefix "http://10." p then p
    else anubis.${instance}.settings.TARGET or null;

  backendEndpoints = lib.filter (e: e.url != null) (lib.mapAttrsToList (name: vh: {
    inherit name interval;
    group = "backends";
    url = backendOf name vh;
    # Many apps answer 401/403/302 without a login; a dead one refuses or 5xx.
    conditions = [ "[CONNECTED] == true" "[STATUS] < 500" ];
    alerts = ntfyAlert;
  }) (removeAttrs gatewayCfg.services.nginx.virtualHosts [
    "status.bspwr.com" # this page; gatus checking itself says nothing
  ]));

  # tailnet.nix must match what headscale actually assigned.
  tailnet = import ../tailnet.nix;
  dnsEndpoints = lib.mapAttrsToList (node: ip: {
    name = "${node}.whimsy.ts";
    group = "tailnet-dns";
    url = "100.100.100.100";
    dns = { query-name = "${node}.whimsy.ts"; query-type = "A"; };
    inherit interval;
    conditions = [ "[DNS_RCODE] == NOERROR" "[BODY] == ${ip}" ];
    alerts = ntfyAlert;
  }) tailnet;

  gatewayEndpoint = {
    name = "gateway";
    group = "backends";
    url = "tcp://${edge.gateway.ip}:443";
    inherit interval;
    conditions = [ "[CONNECTED] == true" ];
    alerts = ntfyAlert;
  };

  port = 8085;
in
{
  # bastion's publish-only ntfy token (modules/failure-notify.nix).
  sops.templates."gatus-env".content = ''
    NTFY_TOKEN=${config.sops.placeholder.ntfy_token}
  '';

  services.gatus = {
    enable = true;
    environmentFile = config.sops.templates."gatus-env".path;
    settings = {
      web = { address = "0.0.0.0"; inherit port; };
      ui = { title = "Homelab, inside"; header = "Homelab, inside"; };
      # History starts over when gatus restarts; alerts don't depend on it.
      storage.type = "memory";
      alerting.ntfy = {
        # failureNotify.url is the topic URL: server, then topic.
        url = dirOf config.homelab.failureNotify.url;
        topic = baseNameOf config.homelab.failureNotify.url;
        token = "\${NTFY_TOKEN}";
        priority = 4;
        default-alert = {
          failure-threshold = 3;
          success-threshold = 2;
          send-on-resolved = true;
        };
      };
      endpoints = [ gatewayEndpoint ] ++ backendEndpoints ++ dnsEndpoints;
    };
  };

  # Only the gateway may fetch the page (it serves status.bspwr.com).
  networking.firewall.interfaces.${edge.gateway.interface}.allowedTCPPorts = [ port ];
}
