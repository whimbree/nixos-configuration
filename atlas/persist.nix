# The root is wiped at every boot (boot.nix); these survive, on rpool/safe.
# nixos-anywhere puts the first copies in place (docs/atlas.md).
{ lib, ... }:
let
  bind = device: { inherit device; fsType = "none"; options = [ "bind" ]; };
in {
  fileSystems = {
    "/var/lib/tailscale" = bind "/persist/var/lib/tailscale";
    "/var/lib/acme" = bind "/persist/var/lib/acme";
    "/var/db/sudo" = bind "/persist/var/db/sudo";
    "/root" = bind "/persist/root";
    # Keeps auto-allocated system users' IDs stable across the wipe; needed
    # before the users are set up, hence in the initrd.
    "/var/lib/nixos" = (bind "/persist/var/lib/nixos") // { neededForBoot = true; };
    "/var/lib/ntfy-sh" = bind "/services/ntfy";
    "/var/lib/gatus" = bind "/services/gatus";
    "/var/lib/systemd/timers" = bind "/persist/var/lib/systemd/timers";
  };

  # sshd reads its host key from /persist directly. Not a bind mount over
  # /etc/ssh: that hides the sshd_config NixOS puts there, and sshd won't
  # start (wheatley's works only because a past switch wrote the config
  # links into its /persist).
  services.openssh.hostKeys = [
    { path = "/persist/etc/ssh/ssh_host_ed25519_key"; type = "ed25519"; }
  ];

  # For journalctl across boots.
  environment.etc."machine-id".source = "/persist/etc/machine-id";

  # The mount points' sources, in case a later change adds one.
  systemd.tmpfiles.rules = [
    "d /persist/var/lib/tailscale 0700 root root -"
    "d /persist/var/lib/acme 0755 root root -"
    "d /persist/var/db/sudo 0711 root root -"
    "d /persist/root 0700 root root -"
    "d /persist/var/lib/systemd/timers 0755 root root -"
    "d /services/ntfy 0755 root root -"
    "d /services/gatus 0755 root root -"
  ];
}
