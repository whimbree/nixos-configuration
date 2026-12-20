{ config, pkgs, lib, ... }:
# Nightly: build wheatley's system from the repo's main branch here and push
# it with deploy-rs (deploy.nodes.wheatley in flake.nix). wheatley has one
# CPU and can't compile its own system while serving traffic.
#
# If the new system leaves wheatley unreachable over SSH, wheatley rolls
# itself back and this unit fails, which sends an ntfy alert. New kernels
# take effect only after a manual reboot of wheatley.
#
# One-time setup, on bastion (before or after switching to this config):
#   sudo install -d -m 700 /persist/var/lib/wheatley-deploy
#   sudo ssh-keygen -t ed25519 -N "" -C deploy@bastion \
#     -f /persist/var/lib/wheatley-deploy/id_ed25519
# and put the .pub line in wheatley/deploy.nix.
let
  home = "/persist/var/lib/wheatley-deploy";
  # The same for every host bastion deploys to (deploy.nodes in flake.nix).
  deployService = host: {
    description = "Build ${host}'s system and push it with deploy-rs";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.deploy-rs config.nix.package pkgs.git pkgs.openssh ];
    environment = {
      HOME = home;
      DEPLOY_FLAKE = "github:whimbree/nixos-configuration";
      # Fetch main afresh on every run. Nix otherwise reuses its cached copy
      # of a github: ref for up to an hour, and a run started soon after a
      # push would deploy the previous main.
      NIX_CONFIG = "tarball-ttl = 0";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "wheatley-deploy";
      Group = "wheatley-deploy";
      WorkingDirectory = home;
      TimeoutStartSec = "2h";
    };
    # --skip-checks: don't evaluate the whole flake's checks first (a `nix
    # flake check` over every configuration, nightly). It skips no signature
    # or trust check: what gets deployed is trusted because it is main on
    # GitHub (see the backlog: authenticated deploys).
    script = ''
      exec deploy --skip-checks \
        --ssh-opts "-i ${home}/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes" \
        "$DEPLOY_FLAKE#${host}"
    '';
    unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
  };

  # atlas (atlas/meta.nix) once it's installed, with the same key
  # and account: its deploy.nix accepts the same public key.
  atlas = import ../atlas/meta.nix;
in {
  users.users.wheatley-deploy = {
    isSystemUser = true;
    group = "wheatley-deploy";
    inherit home;
  };
  users.groups.wheatley-deploy = { };
  # deploy-rs builds through the nix-daemon, which bastion opens only to
  # root, wheel and this account (microvm-confine.nix); not a trusted user.
  nix.settings.allowed-users = [ "wheatley-deploy" ];
  # Z: the key may have been made by root before this account existed.
  systemd.tmpfiles.rules = [
    "d ${home} 0700 wheatley-deploy wheatley-deploy -"
    "Z ${home} - wheatley-deploy wheatley-deploy -"
  ];

  systemd.services.deploy-wheatley = deployService "wheatley";
  systemd.services.deploy-atlas = lib.mkIf atlas.installed (deployService "atlas");

  # After bastion's own 04:00 upgrade.
  systemd.timers.deploy-wheatley = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*-*-* 05:00:00";
  };
  # After wheatley's, so the two don't build at once.
  systemd.timers.deploy-atlas = lib.mkIf atlas.installed {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*-*-* 05:30:00";
  };

  # Its host key, so the push can check it (wheatley's is in
  # replication.nix). Without it the 2026-11-30 push failed with "Host key
  # verification failed". Recorded when atlas was installed (2026-11-28).
  programs.ssh.knownHosts.atlas = lib.mkIf atlas.installed {
    hostNames = [ "atlas" "atlas.whimsy.ts" atlas.tailnetIp ];
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAlBO0wwktbt2Z1YOE0AU27vJsyThpVmwm1P7KDAZdNs";
  };
}
