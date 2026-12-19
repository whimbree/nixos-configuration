{ config, lib, pkgs, ... }: {
  # wheatley decrypts its secrets with its age key (modules/sops-host-key.nix;
  # &wheatley in ../.sops.yaml). Decrypted secrets are placed under
  # /run/secrets (tmpfs).
  imports = [ ../modules/sops-host-key.nix ];
  sops.defaultSopsFile = ../secrets/wheatley.yaml;
}
