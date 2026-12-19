{ lib, pkgs, ... }:
# The host's own age key for sops: a post-quantum hybrid (ML-KEM-768 +
# X25519) identity, which an SSH host key can't provide. sops-nix creates it
# at activation if it's missing (age-keygen makes post-quantum keys by
# default), so a fresh host needs no manual step.
# On /persist for the same reason as the SSH key: the root is rolled back on
# every boot, and /persist is mounted in initrd, before sops runs.
let
  keyFile = "/persist/etc/sops/age.key";
in
{
  sops.age.keyFile = keyFile;
  sops.age.generateKey = true;

  # Its recipient (the public key, for .sops.yaml), readable without root:
  #   cat /run/sops-age.pub
  system.activationScripts.sops-host-key-pub = lib.stringAfter [ "generate-age-key" ] ''
    if [ -f ${keyFile} ]; then
      ${pkgs.age}/bin/age-keygen -y ${keyFile} > /run/sops-age.pub.tmp \
        && chmod 0644 /run/sops-age.pub.tmp \
        && mv -f /run/sops-age.pub.tmp /run/sops-age.pub \
        || echo "sops-host-key: could not write /run/sops-age.pub" >&2
    fi
  '';
}
