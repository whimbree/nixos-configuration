{
  description = "Whimbree's NixOS Flake";

  inputs = {
    # The blog's source, theme submodule included (bastion/hosts/t1/blog.nix).
    blog = {
      url = "git+https://github.com/whimbree/blog?submodules=1";
      flake = false;
    };
    # Tracks nixos/nixpkgs-channels unstable branch.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Nix User Repository
    # nur = {
    #   url = "github:nix-community/NUR";
    #   inputs.nixpkgs.follows = "nixpkgs";
    # };

    # home-manager, used for managing user configuration
    home-manager = {
      url = "github:nix-community/home-manager/release-24.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    microvm = {
      url = "github:whimbree/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    btc-clients-nix = {
      url = "github:emmanuelrosa/btc-clients-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    impermanence.url = "github:nix-community/impermanence";

    # sops-nix: encrypted secrets management
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # liquid: self-hosted AI agent + software factory (runs in the liquidagent VM)
    liquid = {
      url = "github:whimbree/liquidagent";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    latte-dock.url = "github:whimbree/lattecotta-dock";

    # Daily-updated AI coding agents. Do not follows nixpkgs: their packages
    # are built against their pinned nixpkgs-unstable and served from the
    # Numtide cache. Following our nixpkgs would miss the cache and can break
    # against a stable branch (see llm-agents.nix README).
    llm-agents.url = "github:numtide/llm-agents.nix";

    # Pushes wheatley's system from bastion (nightly) or megakill (by hand),
    # rolling back on its own if the new system cuts off SSH. See deploy below.
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Partitions and formats atlas's disk at install (nixos-anywhere).
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, microvm, btc-clients-nix, ... }@inputs:
    let
      observability = import ./observability.nix { lib = nixpkgs.lib; };
      edge = import ./edge.nix { lib = nixpkgs.lib; };

      # Helper function for MicroVMs
      mkMicroVM = path:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            inherit inputs self observability edge;
            vmName = nixpkgs.lib.removeSuffix ".nix" (baseNameOf path);
          };
          modules = [
            microvm.nixosModules.microvm
            inputs.sops-nix.nixosModules.sops # secrets (gated per-VM via registry)
            ./bastion/modules/microvm-defaults.nix # Common VM config
            ./bastion/modules/vm-nfs-mounts.nix # NFS mounts from bastion
            ./modules/dns-guard.nix # no plain DNS leaving the VM
            ./modules/nftables.nix # the firewall as one nftables ruleset
            ./bastion/modules/container-auto-update.nix
            ./modules/lix.nix
            ./modules/observability-agent.nix
            path
          ];
        };

      # Helper for physical hosts.
      # Shared profiles (./profiles) and capability modules (./modules) are
      # injected automatically.
      # - modules: host-specific NixOS module files (required)
      # - extraModules: additional NixOS modules, e.g. impermanence (optional)
      # - specialArgs: extra flake-level arguments passed to all modules (optional)
      mkHost = {
        modules,
        extraModules ? [],
        specialArgs ? {},
      }:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            inherit inputs self observability edge;
          } // specialArgs;
          modules = [
            # Physical hosts record the config-repo commit they were built
            # from (visible in nixos-version and telemetry). MicroVMs skip
            # this deliberately: baking the commit into every guest closure
            # would make the weekly updater restart all VMs after any commit,
            # including docs-only ones.
            { system.configurationRevision = self.rev or self.dirtyRev or null; }
          ] ++ (import ./profiles) ++ (import ./modules) ++ extraModules ++ modules;
        };
    in {
      nixosConfigurations = {
        # Physical hosts
        "megakill" = mkHost {
          modules = [ ./megakill/configuration.nix ];
          extraModules = [
            # nur.modules.nixos.default
            inputs.impermanence.nixosModules.impermanence
            # sops-nix: scoped to megakill for the .smbcredentials pilot.
            # Promote to mkHost once validated.
            inputs.sops-nix.nixosModules.sops
            inputs.latte-dock.nixosModules.default
            ({ pkgs, ... }: {
              nixpkgs.overlays = [
                (final: prev: {
                  # Only override specific packages
                  bisq =
                    btc-clients-nix.packages.${pkgs.stdenv.hostPlatform.system}.bisq;
                })
              ];
            })
          ];
          specialArgs = {
            machineConfig = import ./megakill/machineConfig.nix;
          };
        };

        "bastion" = mkHost {
          modules = [ ./bastion/configuration.nix ];
          extraModules = [
            microvm.nixosModules.host
            inputs.sops-nix.nixosModules.sops
          ];
        };

        "wheatley" = mkHost {
          modules = [ ./wheatley/configuration.nix ];
          extraModules = [
            inputs.sops-nix.nixosModules.sops
          ];
        };

        # The Miami VPS; see atlas/meta.nix and docs/atlas.md.
        "atlas" = mkHost {
          modules = [ ./atlas/configuration.nix ];
          extraModules = [
            inputs.sops-nix.nixosModules.sops
            inputs.disko.nixosModules.disko
          ];
        };

        # Tier 0 - Infrastructure/DMZ (exposed, hardened)
        "gateway" = mkMicroVM ./bastion/hosts/t0/gateway.nix;

        # Tier 1 - Low value, high risk (untrusted workloads)
        "airvpn-sweden" = mkMicroVM ./bastion/hosts/t1/airvpn-sweden.nix;
        "airvpn-usa" = mkMicroVM ./bastion/hosts/t1/airvpn-usa.nix;
        "blog" = mkMicroVM ./bastion/hosts/t1/blog.nix;
        "airvpn-switzerland" =
          mkMicroVM ./bastion/hosts/t1/airvpn-switzerland.nix;
        "webrtc" = mkMicroVM ./bastion/hosts/t1/webrtc.nix;
        # Unregistered in bastion/vm-registry.nix while unused.
        # "liquidagent" = mkMicroVM ./bastion/hosts/t1/liquidagent.nix;
        # "forgejo-runner" = mkMicroVM ./bastion/hosts/t1/forgejo-runner.nix;

        # Tier 2 - Medium value (personal but not critical)
        "jellyfin" = mkMicroVM ./bastion/hosts/t2/jellyfin.nix;
        "filebrowser" = mkMicroVM ./bastion/hosts/t2/filebrowser.nix;
        "navidrome" = mkMicroVM ./bastion/hosts/t2/navidrome.nix;

        # Tier 3 - High value, sensitive
        "immich" = mkMicroVM ./bastion/hosts/t3/immich.nix;
        "nextcloud" = mkMicroVM ./bastion/hosts/t3/nextcloud.nix;
        # "syncthing" = mkMicroVM ./bastion/hosts/t3/syncthing.nix;
        "sftpgo" = mkMicroVM ./bastion/hosts/t3/sftpgo.nix;
        "webdav" = mkMicroVM ./bastion/hosts/t3/webdav.nix;
        "fluxer" = mkMicroVM ./bastion/hosts/t3/fluxer.nix;
        "forgejo" = mkMicroVM ./bastion/hosts/t3/forgejo.nix;
        "observability" = mkMicroVM ./bastion/hosts/t3/observability.nix;
      };

      # Standalone packages (also consumed by hosts via overlays). Useful for
      # `nix build .#gpgfrontend` and eventual nixpkgs upstreaming.
      packages.x86_64-linux = {
        gpgfrontend =
          nixpkgs.legacyPackages.x86_64-linux.callPackage
            ./megakill/modules/gpgfrontend/package.nix { };
      };

      # deploy-rs targets. wheatley has one CPU and chokes compiling what
      # cache.nixos.org lacks, so it never builds its own system: bastion
      # builds it and pushes it nightly (bastion/deploy-wheatley.nix), or
      # from megakill by hand:
      #   nix shell nixpkgs#deploy-rs -c deploy .#wheatley --ssh-user bree --interactive-sudo true
      # After switching, deploy-rs reconnects; if it can't within
      # confirmTimeout, the host rolls itself back. atlas (1 GB of RAM)
      # is deployed the same way, once atlas/meta.nix has its address.
      deploy.nodes = let
        system = "x86_64-linux";
        pkgs = nixpkgs.legacyPackages.${system};
        # The activation wrapper uses nixpkgs' deploy-rs build, which is in
        # cache.nixos.org, instead of building deploy-rs from source.
        deployLib = (import nixpkgs {
          inherit system;
          overlays = [
            inputs.deploy-rs.overlays.default
            (final: prev: {
              deploy-rs = {
                inherit (pkgs) deploy-rs;
                lib = prev.deploy-rs.lib;
              };
            })
          ];
        }).deploy-rs.lib;
        node = host: address: {
          # Tailscale IPv4: the deploy key is only accepted from bastion's
          # Tailscale IPv4 address, and the name also resolves to IPv6.
          hostname = address;
          sshUser = "deploy";
          user = "root";
          magicRollback = true;
          autoRollback = true;
          confirmTimeout = 60;
          profiles.system.path =
            deployLib.activate.nixos self.nixosConfigurations.${host};
        };
        atlas = import ./atlas/meta.nix;
      in {
        wheatley = node "wheatley" "100.64.0.3";
      } // nixpkgs.lib.optionalAttrs (atlas.tailnetIp != null) {
        atlas = node "atlas" atlas.tailnetIp;
      };

      # Helper scripts for easier deployment
      # apps.x86_64-linux = {
      #   # Deploy all VMs
      #   deploy-all = {
      #     type = "app";
      #     program = toString (nixpkgs.legacyPackages.x86_64-linux.writeScript "deploy-all" ''
      #       #!/bin/bash
      #       echo "Deploying bastion host..."
      #       nixos-rebuild switch --flake .#bastion --target-host bastion

      #       echo "Deploying all VMs..."
      #       for vm in sni-proxy jellyfin sonarr radarr prowlarr delugevpn nextcloud immich; do
      #         echo "Building $vm..."
      #         nixos-rebuild switch --flake .#$vm
      #       done
      #     '');
      #   };

      #   # Deploy by tier
      #   deploy-t1 = {
      #     type = "app";
      #     program = toString (nixpkgs.legacyPackages.x86_64-linux.writeScript "deploy-t1" ''
      #       #!/bin/bash
      #       for vm in jellyfin sonarr radarr prowlarr delugevpn; do
      #         echo "Building $vm..."
      #         nixos-rebuild switch --flake .#$vm
      #       done
      #     '');
      #   };

      #   deploy-t3 = {
      #     type = "app";
      #     program = toString (nixpkgs.legacyPackages.x86_64-linux.writeScript "deploy-t3" ''
      #       #!/bin/bash
      #       for vm in nextcloud immich vaultwarden; do
      #         echo "Building $vm..."
      #         nixos-rebuild switch --flake .#$vm
      #       done
      #     '');
      #   };
      # };
    };
}
