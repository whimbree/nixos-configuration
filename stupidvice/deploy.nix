{ pkgs, ... }:
# Lets bastion push stupidvice's system with deploy-rs, as for wheatley (see
# wheatley/deploy.nix, deploy.nodes in flake.nix and bastion/deploy-wheatley.nix).
# 1 GB of RAM can't evaluate or build a NixOS system, so it never builds its
# own. The account is root-equivalent; only bastion's deploy key, from
# bastion's Tailscale IPv4 address, with no forwarding or terminal, gets in.
let
  # Private half: bastion:/persist/var/lib/wheatley-deploy/id_ed25519.
  bastionDeployKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAF9rQHGwpvT1mrZMyKJjCDY+uGYaeAbpa71xXlA3iao deploy@bastion";
  bastionTailscaleIp = "100.64.0.4";
in {
  users.users.deploy = {
    isSystemUser = true;
    group = "deploy";
    home = "/var/empty";
    shell = pkgs.bash;
    openssh.authorizedKeys.keys = [
      ''restrict,from="${bastionTailscaleIp}" ${bastionDeployKey}''
    ];
  };
  users.groups.deploy = { };

  security.sudo.extraRules = [{
    users = [ "deploy" ];
    commands = [{ command = "ALL"; options = [ "NOPASSWD" ]; }];
  }];

  # Accept the unsigned store paths bastion builds, and admins pushing from
  # megakill with nixos-rebuild --target-host.
  nix.settings.trusted-users = [ "deploy" "@wheel" ];
}
