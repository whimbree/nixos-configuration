# SSH key exchange: post-quantum hybrids only. Every client is a current
# OpenSSH of ours (megakill, bastion's deploy and backup jobs), so nothing
# needs the classical fallbacks.
{ config, lib, ... }:
let
  kex = [ "mlkem768x25519-sha256" "sntrup761x25519-sha512" "sntrup761x25519-sha512@openssh.com" ];
in {
  services.openssh.settings.KexAlgorithms = kex;
  boot.initrd.network.ssh.extraConfig = lib.mkIf config.boot.initrd.network.ssh.enable ''
    KexAlgorithms ${lib.concatStringsSep "," kex}
  '';
}
