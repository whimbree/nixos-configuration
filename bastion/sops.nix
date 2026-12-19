{ ... }: {
  # bastion decrypts its own secrets with its age key (modules/sops-host-key.nix;
  # &bastion in ../.sops.yaml). Decrypted secrets are placed under /run/secrets
  # (tmpfs). Per-MicroVM secrets are separate; see modules/sops-vm-keys.nix.
  imports = [ ../modules/sops-host-key.nix ];
  sops.defaultSopsFile = ../secrets/bastion.yaml;
}
