{ lib, pkgs, ... }:
# Nothing root runs for a MicroVM may be changed by the VMM. microvm.nix's
# host module (microvm-nix/microvm.nix#628, still open) makes the state
# directory and every VM's directory the microvm user's, and its root units
# run programs from there: microvm-tap-interfaces@ runs current/bin/tap-up
# and booted/bin/tap-down as root, microvm@ runs current/bin/microvm-register
# as root ("+"). A VMM taken over (all run as microvm) could swap those and
# be root on bastion at the VM's next restart. Upstream's fix (#635) only
# covers VMs declared in the host config; ours are imperative (microvm -c,
# microvm -uR).
#
# So: the state directory is root's; each VM's directory is root's, group
# kvm, sticky (1770): the VMM still creates its sockets and images there, but
# can't replace or remove what root owns (current, booted, flake, toplevel).
# booted is written by root too. Phase 1 of the VMM confinement; one identity
# per VM and systemd sandboxing are next.
let
  stateDir = "/var/lib/microvms";
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  vms = lib.attrNames vmLib.getAllVMs;
  rootOwned = [ "current" "booted" "flake" "toplevel" ];
in {
  systemd.tmpfiles.settings."10-microvm"."${stateDir}".d = lib.mkForce {
    user = "root";
    group = "root";
    mode = "0755";
  };
  systemd.tmpfiles.settings."11-microvm-confine" = lib.genAttrs
    (map (vm: "${stateDir}/${vm}") vms)
    (_: { d = { user = "root"; group = "kvm"; mode = "1770"; }; });

  # microvm.nix runs this as the microvm user, which leaves booted (whose
  # bin/tap-down root runs) the VMM's.
  systemd.services."microvm-set-booted@".serviceConfig = {
    User = lib.mkForce "root";
    Group = lib.mkForce "root";
  };

  # Existing pointers from before: hand them to root (without following them).
  # Every VM directory, also those of VMs no longer in the registry.
  systemd.services.microvm-confine-pointers = {
    description = "Make MicroVM runner pointers root's";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    before = [ "microvms.target" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.coreutils ];
    script = ''
      for d in ${stateDir}/*/; do
        [ -L "''${d%/}" ] && continue
        chown root:kvm "$d"; chmod 1770 "$d"
        for f in ${lib.concatStringsSep " " rootOwned}; do
          p=$d$f
          if [ -e "$p" ] || [ -L "$p" ]; then chown -h root:root "$p"; fi
        done
      done
    '';
  };
}
