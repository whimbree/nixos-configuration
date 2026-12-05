{ lib, pkgs, vmName, mkVMNetworking, inputs, ... }:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  # Generate networking from registry data
  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };

  # The site, built from the blog flake input. A new post goes live with
  #   nix flake update blog   (commit, push)   then   microvm -uR blog
  site = pkgs.callPackage ./blog-site.nix { src = inputs.blog; };
in {
  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix),
    # with its Nix store on a disk image instead of the virtiofs share.
    hypervisor = "firecracker";
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 768;
    shares = [ ];
    vcpu = 2;
  };

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  # Static files served by nginx itself; TLS ends at the gateway.
  services.nginx = {
    enable = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;
    virtualHosts."blog.bspwr.com" = {
      default = true;
      root = site;
      extraConfig = "error_page 404 /404.html;";
    };
  };
  networking.firewall.allowedTCPPorts = [ 80 ];
}
