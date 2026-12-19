{ ... }: {
  # Decrypted with the age key derived from the SSH host key, which
  # nixos-anywhere puts in /persist (docs/atlas.md); its public half is
  # &atlas in ../.sops.yaml. Read from /persist, not /etc/ssh: the bind
  # mount isn't there yet when sops runs in early activation (see
  # wheatley/sops.nix).
  imports = [ ../modules/sops-host-key.nix ];
  sops.defaultSopsFile = ../secrets/atlas.yaml;
  sops.age.sshKeyPaths = [ "/persist/etc/ssh/ssh_host_ed25519_key" ];
}
