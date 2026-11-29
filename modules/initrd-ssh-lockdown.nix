{ config, lib, ... }:
# The initrd's SSH (remote disk unlock on bastion, wheatley, atlas) logs in
# as root, and the systemd initrd has a shell with coreutils, mount, zfs and
# cryptsetup: whoever gets in could open the disks, read or change anything,
# or plant something in the system about to boot. All it is for is typing
# the passphrase, so that is all it allows: every login runs the password
# prompt and nothing else, with no forwarding or tunnels.
#
# Unlocking stays `ssh root@<host>` (or the unlock aliases): the prompt
# appears straight away. Use a terminal (plain ssh gives you one): a login
# without one answers the prompt with an empty passphrase, which counts as
# a failed attempt. Anything beyond the prompt means the provider's console.
# tests/edge-initrd-unlock.nix checks that a shell command never runs.
{
  config = lib.mkIf config.boot.initrd.network.ssh.enable {
    boot.initrd.network.ssh.extraConfig = ''
      ForceCommand systemd-tty-ask-password-agent --query
      AllowTcpForwarding no
      AllowStreamLocalForwarding no
      AllowAgentForwarding no
      X11Forwarding no
      PermitTunnel no
      PermitUserEnvironment no
    '';
  };
}
