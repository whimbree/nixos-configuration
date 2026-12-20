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
  enable = true;
  live = true;

  # Rollout checklist (keep up to date; the plan was agreed 2026-11-25).
  # tests/edge-relay.nix runs the whole path in VMs; run it after any change.
  #  0. [x] Flags, both off; the staged work committed inert.
  #  1. [x] enable = true, deployed and checked 2026-11-28: tunnel up (12 ms),
  #         all 25 sites answer the same through the relay as direct, coturn
  #         STUN through the relay sees the client's real address, Monero
  #         RPC through the relay, tailnet names resolve to bastion. (forgejo's
  #         git SSH looked dead: its Go server waits for the client to speak
  #         first, so banner probes saw nothing. It works, on port 2222.)
  #         Found broken before the relay, still to fix: coturn's TLS
  #         listener (5349) is down in the webrtc VM.
  #         How it was deployed:
  #         a. On wheatley, in /services/headscale/config/config.yaml (not in
  #            Nix): derp.server.stun_listen_addr: "0.0.0.0:3479" and
  #            dns.extra_records_path: /etc/headscale/extra-records.json.
  #            Both take effect when the deploy restarts the container.
  #         b. Deploy bastion (gateway VM included), then wheatley.
  #         Check: wg-edge handshake on both ends; the sites through the relay
  #         with curl --resolve <domain>:443:<relay ip>; real client IPs in the
  #         gateway's logs; git SSH and TURN through the relay IP; tailnet
  #         names resolving to home.tailnetIp; iperf3 across wg-edge.
  #  2. [x] Home path (built; live with step 1): headscale extra_records point
  #         every gateway vhost at bastion's tailnet address, and bastion hands
  #         80/443 from tailscale0 to the gateway. LAN devices without
  #         Tailscale hairpin through the relay unless the router's dnsmasq
  #         answers for the domains (Merlin: /jffs/configs/dnsmasq.conf.add,
  #         address=/<domain>/192.168.69.59) -- optional.
  #  3. [x] Cutover built behind `live` (tests/edge-relay.nix):
  #         - porkbun-ddns publishes the address relay.hostname resolves to;
  #         - coturn advertises relay.hostname's address (watcher restarts it
  #           and LiveKit when that changes); LiveKit finds it over STUN;
  #         - VMs go out via the relay (at first only webrtc, forgejo, fluxer
  #           and nextcloud; all but edge.egressExcept since 2026-11-28);
  #           their LAN, VM and tailnet traffic stays local;
  #         - the relay DNATs edge.forwards (git SSH, Monero, coturn, LiveKit)
  #           with client addresses intact.
  #         Checked: Nextcloud Talk uses turn.bspwr.com:3478 and
  #         stun.bspwr.com:3478 (wildcard record, so they follow DDNS).
  #  4. [x] live = true, deployed and checked 2026-11-28: all served names
  #         resolve to the relay (Cloudflare, Google, Quad9); 24 of 25 sites
  #         load through it (redlib 404s either way); webrtc, forgejo,
  #         fluxer and nextcloud egress from the relay; coturn and LiveKit
  #         advertise it. The gateway still egresses from the house (only
  #         Porkbun's API sees that). How it was deployed: on bastion,
  #         nixos-rebuild switch, microvm -uR gateway and webrtc, then
  #         systemctl start deploy-wheatley. DDNS flips the apex
  #         and wildcard records within a minute. Then check that no served
  #         name still resolves to the house (explicit records at Porkbun
  #         wouldn't follow the wildcard), and that a call works.
  #  5. [ ] Done 2026-11-28: the router's port forwards are off, bastion's
  #         DNAT is limited to the LAN (19ccb78). Left: CAA records; a new
  #         house IP last (clone a new WAN MAC), so every old DNS record
  #         points nowhere -- after remote unlock is proven.
  #  Later: CrowdSec on the relay (optional). The Miami box (atlas/) is
  #  built and tested as lookout, exit node and standby relay with failover
  #  (standby, failover below); waiting to be installed (docs/atlas.md).

  # Sites served only to the tailnet. The relay drops them, and the gateway
  # refuses any other source. Tailnet devices reach them through headscale's
  # extra_records, which point every gateway name at bastion.
  tailnetOnly = {
    # Any device the headscale policy lets reach bastion's 80/443: admin
    # devices and guests.
    members = [
      "deluge.bspwr.com"
      "prowlarr.bspwr.com"
      "sonarr.bspwr.com"
      "radarr.bspwr.com"
      "lidarr.bspwr.com"
      "slskd.bspwr.com"
      "media-dc.bspwr.com"
      "status.bspwr.com" # internal gatus, on bastion
    ];
    # Reached through their own tailnet node, so the headscale policy decides
    # who gets in (observability: admin devices only). The gateway serves them
    # only to that node.
    viaNode = [ "observability.bspwr.com" ];
  };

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
    # Looked up at runtime wherever the relay's address is needed (the
    # tunnel endpoint, DDNS, coturn), so a new VPS address needs only a DNS
    # change. Resolves through the whimsical.cloud wildcard today.
    hostname = "relay.whimsical.cloud";
    uplink = "ens3"; # the relay's internet-facing interface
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
      # bastion's tailnet address: where tailnet devices reach the sites
      # directly (headscale extra_records, bastion/edge.nix).
      tailnetIp = (import ./tailnet.nix).bastion;
      publicKey = "CmcOLf5dkvtOx10u1PzTsH3siLC1lW6/fIRRfQgwkgQ=";
    };
    # bastion's initrd: its own small tunnel to the relay, so the cryptkey
    # passphrase can be entered with `ssh -J wheatley root@<ip>` and no port
    # open at the house. Its own key (the initrd sits unencrypted on /boot),
    # which the relay accepts for this /32 only. null: not set up.
    initrd = {
      ip = "10.100.0.6";
      interface = "wg-initrd";
      publicKey = "MaPWYOK3m/cGr2YaF/QqIBON/UqSPKBVbLYRL/WD0gU=";
    };
  };

  gateway = {
    ip = gatewayVM.ip;
    interface = gatewayVM.interfaceID;
    # TLS listener that requires a PROXY protocol header. 443 stays a plain TLS
    # listener for the LAN and the other VMs.
    proxyPort = 8443;
    # TLS with a PROXY protocol header from the tailnet nodes in
    # tailnetOnly.viaNode, so the logs show the real device. Serves only
    # those names.
    viaNodePort = 8444;
  };

  # Every MicroVM on bastion. The relay routes this block into the tunnel.
  vmSubnet = "10.0.0.0/20";

  # Public non-HTTPS ports. The relay DNATs each to the VM, so the VM sees
  # the real client address; bastion sends the replies back into the tunnel
  # (connection mark `routing.mark`). Same ports bastion forwards from the
  # house today (bastion/networking.nix). `to`: the VM's port, when it
  # differs. Ranges use iptables syntax.
  forwards = let
    on = vm: proto: port: { inherit proto port; ip = (vmLib.getVM vm).ip; to = null; };
  in [
    # Public port 22 stays free (for the honeypot later): git over SSH is
    # ssh://git@git.bspwr.com:2222.
    (on "gateway" "udp" "443") # the sites over HTTP/3 (QUIC)
    (on "forgejo" "tcp" "2222") # git over SSH
    ((on "airvpn-switzerland" "tcp" "18089") // { to = "46279"; }) # Monero RPC
    (on "webrtc" "udp" "3478") # coturn STUN/TURN
    (on "webrtc" "tcp" "3478")
    (on "webrtc" "tcp" "5349") # coturn TURN over TLS / DTLS
    (on "webrtc" "udp" "5349")
    (on "webrtc" "udp" "50000:51999") # coturn relay ports
    (on "webrtc" "tcp" "7881") # LiveKit ICE over TCP
    (on "webrtc" "udp" "52000:53999") # LiveKit media
  ];

  # Once `live` is on, every VM's outbound internet traffic leaves through
  # the relay, so webhooks, federation, link previews, update checks and
  # TURN relaying never reveal the house, including from VMs added later.
  # Their LAN, VM and tailnet traffic stays local. The exceptions keep the
  # house connection: the AirVPN VMs, whose own VPN already hides it and
  # whose torrent volume would only load the relay.
  egressExcept = map (vm: (vmLib.getVM vm).ip) [
    "airvpn-sweden"
    "airvpn-switzerland"
    "airvpn-usa"
  ];

  # Policy routing on bastion: connections that arrived through the tunnel,
  # and the VMs' outbound traffic, use this table (default route: the tunnel).
  routing = {
    table = 2045;
    mark = "0x2e"; # connection mark, low byte only (mask 0xff)
    homeMark = "0x2f"; # connections that came in through the house
    uplink = "enp1s0"; # bastion's internet-facing interface
    uplinkAddress = "192.168.69.59"; # bastion on the home network (bastion/boot.nix)
  };

  # A second relay on atlas (atlas/meta.nix), for failover: its own
  # tunnel from bastion, the same relayed HTTPS and forwarded ports. Public
  # DNS points at one relay at a time (the "primary" above, normally); when
  # the primary stops answering over its tunnel for `failover.after` checks,
  # the gateway's DDNS publishes the standby's address instead, coturn and
  # LiveKit follow the published address, and bastion sends the VMs'
  # outbound traffic through the standby. All back once the primary has
  # answered as many checks again. Off until atlas is installed and its
  # uplink known.
  standby = let meta = import ./atlas/meta.nix; in {
    enable = meta.installed && meta.uplink != null;
    host = "atlas";
    hostname = meta.publicName; # it publishes its own address under this name
    uplink = meta.uplink;
    tunnel = {
      interface = "wg-edge2";
      port = 41820;
      relay = {
        ip = "10.100.0.9";
        publicKey = "nZzJZN08WRlQW6d4cdX4dKHcfDSi7uTuiv9twoq19H0=";
      };
      # bastion's end: the same key as on wg-edge (one secret), a separate
      # interface and address.
      home.ip = "10.100.0.10";
    };
    # Replies to connections that came in through the standby.
    routing = { table = 2046; mark = "0x30"; };
  };

  failover = {
    # The VMs' outbound traffic: a table whose default route bastion points
    # at whichever relay is up (bastion/edge.nix, edge-failover).
    egressTable = 2047;
    # Consecutive failed (or, to switch back, successful) checks. bastion's
    # check runs every 15 s and the DNS one every 30 s: about one and two
    # minutes. DNS records have a 60 s TTL on top.
    after = 4;
  };
}
