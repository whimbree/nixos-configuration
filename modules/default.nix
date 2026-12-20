# Capability modules available to every host via flake.nix.
# Everything here is safe to import unconditionally.
[
  ./lix.nix
  ./cryptkey-systemd-ready.nix
  ./observability-agent.nix
  ./snapshot-policy.nix
  ./syncoid-send.nix
  ./kexec-unlock.nix
  ./initrd-ssh-lockdown.nix
  ./tailscale-performance.nix
  ./tailscale-host-firewall.nix
  ./nftables.nix
  ./protect-essentials.nix
  ./dns-guard.nix
  ./ssh-crypto.nix
  ./tls-policy.nix
]
