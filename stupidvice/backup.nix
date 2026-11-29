{ ... }: {
  # Local snapshots; retention is shared (modules/snapshot-policy.nix). Little
  # here is irreplaceable (ntfy and gatus history, the host key), but it costs
  # nothing. bastion could pull copies like wheatley's (bastion/replication.nix)
  # by adding a homelab.syncoidSend client here.
  services.sanoid = {
    enable = true;
    interval = "hourly";
    datasets = {
      "rpool/safe/home".useTemplate = [ "important" ];
      "rpool/safe/persist".useTemplate = [ "important" ];
      "rpool/safe/services".useTemplate = [ "important" ];
    };
  };
}
