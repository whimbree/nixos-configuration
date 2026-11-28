# Public edge: a VPS ("relay") accepts internet traffic for the homelab domains
# and carries it to the bastion gateway VM over WireGuard, so DNS never has to
# point at the house. Single source of truth for the relay, bastion and gateway
# (modules/edge-relay.nix, bastion/edge.nix, bastion/hosts/t0/gateway.nix).
#
# This repository is public: never put the house IP in here.
{ lib }:
let
  vmLib = import ./bastion/lib/vm-lib.nix { inherit lib; };
  gatewayVM = vmLib.getVM "gateway";
in
{
  # enable: build the tunnel and the relayed HTTPS path (wg-edge on bastion
  #   and the relay, the PROXY protocol listener on the gateway, SNI routing
  #   on the relay). Public DNS and the router are untouched, so visitors
  #   still reach the house directly.
  # live: the cutover. Not wired to anything yet; see the checklist below.
  enable = false;
  live = false;

  # Rollout checklist (keep up to date; the plan was agreed 2026-11-25).
  #  0. [x] Flags, both off; the staged work committed inert.
  #  1. [ ] enable = true. Deploy gateway VM, then bastion, then the relay
  #         (bastion's deploy-wheatley job, or deploy-rs from megakill).
  #         Check: wg-edge handshake on both ends; the sites through the relay
  #         with curl --resolve <domain>:443:<relay ip>; real client IPs in the
  #         gateway's logs; iperf3 across wg-edge.
  #  2. [ ] Home path: LAN and tailnet clients keep going straight to bastion,
  #         not out through the relay and back.
  #  3. [ ] Build the cutover behind `live`:
  #         - porkbun-ddns publishes the relay IP instead of the house IP;
  #         - coturn's external-ip = relay.publicIp (it currently asks OpenDNS,
  #           i.e. publishes the house IP to every TURN client);
  #         - outbound via the relay for webrtc, forgejo, fluxer, nextcloud;
  #         - the relay forwards the other public ports: git SSH 2222, the
  #           Monero node, LiveKit and coturn (3478, 5349, 50000-53999/udp);
  #         - check Nextcloud Talk's TURN setting (occ talk:turn:list) points
  #           at turn.gaybottoms.org.
  #  4. [ ] live = true, gateway VM last; DDNS flips DNS to the relay.
  #  5. [ ] Router (Asuswrt-Merlin): remove the port forwards; limit bastion's
  #         DNAT to the LAN; CAA records; new house IP last (clone a new WAN
  #         MAC), so every old DNS record points nowhere.
  #  Later: CrowdSec on the relay (optional).

  # Served by the gateway VM. Matches the apex and every subdomain.
  domains = [
    "bspwr.com"
    "bree.zip"
    "gaybottoms.org"
  ];

  # To move the relay, import modules/edge-relay.nix on the new host and change
  # these plus tunnel.relay.publicKey.
  relay = {
    host = "wheatley";
    publicIp = "199.195.253.35";
  };

  tunnel = {
    interface = "wg-edge";
    # Keep this out of 50000-53999/udp (coturn relay and LiveKit media ranges).
    # WireGuard's usual 51820 would collide once the relay forwards those.
    port = 41820;
    mtu = 1420;
    prefixLength = 30;
    relay = {
      ip = "10.100.0.1";
      publicKey = "7X+mHlG5ohZfY5/yU360XpMaXBsvi8Q8D9CJp7SBPzA=";
    };
    home = {
      ip = "10.100.0.2";
      publicKey = "CmcOLf5dkvtOx10u1PzTsH3siLC1lW6/fIRRfQgwkgQ=";
    };
  };

  gateway = {
    ip = gatewayVM.ip;
    interface = gatewayVM.interfaceID;
    # TLS listener that requires a PROXY protocol header. 443 stays a plain TLS
    # listener for the LAN and the other VMs.
    proxyPort = 8443;
  };
}
