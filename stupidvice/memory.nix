{ lib, ... }: {
  # 1 GB of RAM. Compressed swap in memory first, the swap partition behind it.
  boot.kernelParams = [
    "zswap.enabled=1"
    "zswap.max_pool_percent=25"
    "zswap.compressor=zstd"
    "zswap.zpool=zsmalloc"
  ];
  boot.kernel.sysctl = {
    "vm.swappiness" = 10;
    "vm.min_free_kbytes" = 32768;
  };

  # The observability agent's host defaults (profiles/observability.nix) are
  # sized for bastion; it would be a quarter of this box.
  homelab.observabilityAgent = {
    memoryLimitMiB = lib.mkForce 64;
    memoryMaxMiB = lib.mkForce 192;
    queueMaxMiB = lib.mkForce 512;
    journalMaxUse = lib.mkForce "1G";
  };
}
