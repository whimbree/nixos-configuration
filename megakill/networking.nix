{ lib, ... }: {
  networking.networkmanager.enable = true;
  networking.firewall.enable = true;

  # DNS: tailscale's resolver (100.100.100.100) is the only route while
  # tailscale is up, Cloudflare over TLS (FallbackDNS, profiles/networking-base.nix)
  # when it's down. Until 2026-12-01 megakill had three routes for every name:
  # the global Cloudflare servers, the wired link's DHCP servers (8.8.8.8 and
  # the router, in plain text, handed over by NetworkManager) and tailscale.
  # resolved took whichever answered first, never tailscale, so the tailnet's
  # own records (headplane, the sites straight to bastion; wheatley's headscale)
  # never applied here.
  #
  # Tailscale forwards to headscale's nameservers (Cloudflare) over DNS over
  # HTTPS, as it does for the public resolvers it knows; keep headscale's
  # dns.nameservers.global on such a provider, or queries leave in plain text.
  # The resolved module sets "systemd-resolved", which hands the DHCP servers over.
  networking.networkmanager.dns = lib.mkForce "none";
  networking.nameservers = lib.mkForce [ ];
  services.resolved.settings.Resolve.Domains = lib.mkForce [ ];

  # Enforced, not assumed (modules/dns-guard.nix): verified 2026-12-01 with
  # tcpdump, no port 53 or 853 left megakill even for uncached names.
  homelab.dnsGuard.mode = "enforce";
}
