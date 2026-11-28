{ config, pkgs, lib, self, edge, ... }:
let
  # Every name the gateway serves, pointed at bastion's tailnet address, so
  # tailnet devices reach the sites directly instead of via the relay. Read
  # by headscale through dns.extra_records_path in its config.yaml.
  gatewayVhosts = self.nixosConfigurations.gateway.config.services.nginx.virtualHosts;
  extraRecords = pkgs.writeText "headscale-extra-records.json" (builtins.toJSON ((map
    (name: { inherit name; type = "A"; value = edge.tunnel.home.tailnetIp; })
    (lib.filter (n: n != "_" && !(lib.hasInfix "*" n)) (lib.attrNames gatewayVhosts)))
    # bastion's initrd on its unlock tunnel (ssh -J wheatley root@bastion-unlock).
    ++ [{ name = "bastion-unlock.whimsy.ts"; type = "A"; value = edge.tunnel.initrd.ip; }]));
in {
  systemd.services.podman-network-headscale = {
    description = "Create headscale Podman network";
    wantedBy = [ "multi-user.target" ];
    before = [
      "podman-headscale.service"
      "podman-headplane.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.podman}/bin/podman network exists headscale || \
      ${pkgs.podman}/bin/podman network create headscale
    '';
  };

  virtualisation.oci-containers.containers."headscale" = {
    autoStart = true;
    image = "docker.io/headscale/headscale:v0.25.1";
    volumes = [
      "/services/headscale/config:/etc/headscale"
      "/services/headscale/data:/var/lib/headscale"
    ] ++ lib.optionals edge.enable [
      "${extraRecords}:/etc/headscale/extra-records.json:ro"
    ];
    ports = [
      # STUN for the embedded DERP. With edge.enable, 3478 belongs to coturn
      # (forwarded by the relay), so STUN moves to 3479; config.yaml's
      # derp.server.stun_listen_addr must say 0.0.0.0:3479 to match.
      # /udp: STUN is UDP; without it podman publishes TCP only (it did, so
      # this STUN was unreachable until 2026-11-28).
      (if edge.enable then "0.0.0.0:3479:3479/udp" else "0.0.0.0:3478:3478/udp")
      "127.0.0.1:8080:8080"
    ];
    cmd = [ "serve" ];
    extraOptions = [
      "--network=headscale"
    ];
  };

  virtualisation.oci-containers.containers."headplane" = {
    autoStart = true;
    image = "ghcr.io/tale/headplane:0.5.10";
    volumes = [
      "/services/headplane/config.yaml:/etc/headplane/config.yaml"
      # This should match headscale.config_path in your config.yaml
      "/services/headscale/config/config.yaml:/etc/headscale/config.yaml"
      # Headplane stores its data in this directory
      "/services/headplane/data:/var/lib/headplane"
      # Mount docker socket to use docker integration
      # "/var/run/podman/podman.sock:/var/run/docker.sock:ro"
    ];
    ports = [ "127.0.0.1:3000:3000" ];
    extraOptions = [
      "--network=headscale"
    ];
  };
}
