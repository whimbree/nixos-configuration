{ ... }: {
  # Decrypted with atlas's age key (modules/sops-host-key.nix), which
  # nixos-anywhere puts in /persist at install (scripts/atlas-prepare); its
  # public half is &atlas in ../.sops.yaml.
  imports = [ ../modules/sops-host-key.nix ];
  sops.defaultSopsFile = ../secrets/atlas.yaml;
}
