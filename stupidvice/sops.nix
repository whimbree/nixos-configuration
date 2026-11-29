{ ... }: {
  # Decrypted with the age key derived from the SSH host key, which
  # nixos-anywhere puts in /persist (docs/stupidvice.md); its public half is
  # &stupidvice in ../.sops.yaml. Read from /persist, not /etc/ssh: the bind
  # mount isn't there yet when sops runs in early activation (see
  # wheatley/sops.nix).
  sops.defaultSopsFile = ../secrets/stupidvice.yaml;
  sops.age.sshKeyPaths = [ "/persist/etc/ssh/ssh_host_ed25519_key" ];
}
