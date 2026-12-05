{
  config,
  lib,
  pkgs,
  observability,
  ...
}:
let
  inherit (observability.storage) clickhouseDevice clickhouseZvol;
  vmName = observability.vm.hostname;
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  # Whoever runs its VMM: its own user when sandboxed (microvm-sandbox.nix).
  group = if vmLib.getAllVMs.${vmName}.vmmSandbox then "vm-${vmName}" else "microvm";
in
{
  # Its VMM's group (its own user when sandboxed) gets access to the
  # operator-created ClickHouse zvol only, not to the broad disk group or
  # other host block devices.
  services.udev.extraRules = lib.optionalString config.boot.zfs.enabled ''
    ACTION=="add|change", KERNEL=="zd*", SUBSYSTEM=="block", PROGRAM=="${config.boot.zfs.package}/lib/udev/zvol_id $devnode", RESULT=="${clickhouseZvol}", OWNER="root", GROUP="${group}", MODE="0660"
  '';

  systemd.services.observability-zvol-permissions = {
    description = "Apply and verify observability zvol device permissions";
    # Runs at every VM start (required, not lasting) and never on a switch:
    # a lasting unit that a switch restarted took the VM down with it
    # (Requires, 2026-12-05).
    restartIfChanged = false;
    after = [
      "systemd-udevd.service"
      "zfs-import.target"
    ];
    before = [ "microvm@${vmName}.service" ];
    path = [
      pkgs.coreutils
      pkgs.systemd
    ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      if [[ ! -b ${lib.escapeShellArg clickhouseDevice} ]]; then
        echo "Required observability zvol is absent: ${clickhouseDevice}" >&2
        exit 1
      fi

      udevadm trigger \
        --action=change \
        --name-match=${lib.escapeShellArg clickhouseDevice} \
        --settle

      permissions=$(stat -Lc '%G:%a' ${lib.escapeShellArg clickhouseDevice})
      if [[ "$permissions" != "${group}:660" ]]; then
        echo "Unexpected observability zvol permissions: $permissions" >&2
        exit 1
      fi
    '';
  };

  systemd.services."microvm@${vmName}" = {
    # This is an instance-specific extension of the generic imperative
    # microvm@.service, not a replacement unit. Without a drop-in, the
    # generated instance file shadows the template and has no ExecStart.
    overrideStrategy = "asDropin";
    after = [ "observability-zvol-permissions.service" ];
    requires = [ "observability-zvol-permissions.service" ];
  };
}
