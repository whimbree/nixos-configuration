# Single source of truth for all VMs
{
  # Defaults are merged into every registered VM before derived fields such as
  # hostname, IP, MAC, and interface ID are calculated. Individual VMs may
  # override these values (for example, `observability = false`).
  defaults = {
    hypervisor = "bastion";
    observability = true;
    # Mounts something from bastion over NFS. Only these VMs may reach its
    # NFS server (bastion/networking.nix); a VM with NFS mounts that isn't
    # marked fails its own build (microvm-defaults.nix).
    nfsClient = false;
    # Firecracker VMM confined (bastion/microvm-sandbox.nix): its own user, a
    # sandbox that sees only its own files. Turned on VM by VM.
    vmmSandbox = false;
  };

  vms = {
    # Tier 0 - Infrastructure/DMZ
    gateway = {
      tier = 0;
      index = 1;
      vmmSandbox = true;
      autostart = true;
      sops = true; # derive an age key image; secrets/bastion/gateway.yaml
      description = "Reverse proxy for external access";
    };

    airvpn-sweden = {
      tier = 1;
      index = 1;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      description = "Airvpn Sweden + Tailscale";
    };

    airvpn-usa = {
      tier = 1;
      index = 2;
      vmmSandbox = true;
      autostart = true;
      description = "Airvpn USA + Tailscale";
    };

    blog = {
      tier = 1;
      index = 3;
      vmmSandbox = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/blog.yaml (ntfy token)
      description = "Blog";
    };

    airvpn-switzerland = {
      tier = 1;
      index = 4;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/airvpn-switzerland.yaml (ntfy token)
      description = "Airvpn Switzerland + Tailscale";
    };

    webrtc = {
      tier = 1;
      index = 5;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derive an age key image; secrets/bastion/webrtc.yaml
      description = "WebRTC services (coturn, LiveKit)";
    };

    # Unused for now. To re-enable, uncomment here and in flake.nix.
    # liquidagent = {
    #   tier = 1;
    #   index = 6;
    #   autostart = true;
    #   sops = true; # derive an age key image; secrets/bastion/liquidagent.yaml (initial login password)
    #   description = "Liquid: self-hosted AI agent + software factory";
    # };

    # Unused for now; also needs migrating to services.forgejo-runner before
    # it evaluates again. To re-enable, uncomment here and in flake.nix.
    # forgejo-runner = {
    #   tier = 1;
    #   index = 7;
    #   autostart = false;
    #   sops = true; # derive an age key image; secrets/bastion/forgejo-runner.yaml (runner registration token)
    #   description = "Forgejo Actions runner (untrusted CI workloads)";
    # };

    jellyfin = {
      tier = 2;
      index = 1;
      nfsClient = true;
      autostart = true;
      vmmSandbox = true;
      description = "Jellyfin 10.11.x";
    };

    filebrowser = {
      tier = 2;
      index = 2;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/filebrowser.yaml
      description = "Filebrowser";
    };

    navidrome = {
      tier = 2;
      index = 4;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      description = "Navidrome music server";
    };

    immich = {
      tier = 3;
      index = 1;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/immich.yaml (ntfy token)
      description = "Immich";
    };

    nextcloud = {
      tier = 3;
      index = 2;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      description = "Nextcloud";
    };

    # syncthing = {
    #   tier = 3;
    #   index = 4;
    #   autostart = true;
    #   description = "Syncthing file synchronization";
    # };

    sftpgo = {
      tier = 3;
      index = 5;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/sftpgo.yaml (ntfy token)
      description = "SFTPGo";
    };

    webdav = {
      tier = 3;
      index = 6;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/webdav.yaml (ntfy token)
      description = "Webdav for Duplicati backups";
    };

    fluxer = {
      tier = 3;
      index = 7;
      vmmSandbox = true;
      nfsClient = true;
      autostart = true;
      sops = true; # derive an age key image; secrets/bastion/fluxer.yaml
      description = "Fluxer chat server";
    };

    forgejo = {
      tier = 3;
      index = 8;
      vmmSandbox = true;
      autostart = true;
      description = "Forgejo git forge";
    };

    observability = {
      tier = 3;
      index = 9;
      vmmSandbox = true; # crosvm with its own jail (microvm-sandbox.nix)
      nfsClient = true;
      autostart = true;
      sops = true; # derived age key; secrets/bastion/observability.yaml
      description = "ClickStack observability platform";
    };

  };
}
