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
# microvm (or its own VMM user's, microvm-sandbox.nix), sticky (1770): the
# VMM still creates its sockets and images there, but can't replace or
# remove what root owns (current, booted, flake, toplevel).
# booted is written by root too. Phase 1 of the VMM confinement; one identity
# per VM and systemd sandboxing are next.
let
  stateDir = "/var/lib/microvms";
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  # Symlinks into the store root acts on; flake (a file) is root's too.
  storeLinks = [ "current" "booted" "toplevel" ];
  vmUnits = lib.concatMap (n: [
    "microvm@${n}.service"
    "microvm-tap-interfaces@${n}.service"
    "microvm-macvtap-interfaces@${n}.service"
    "microvm-pci-devices@${n}.service"
    "microvm-virtiofsd@${n}.service"
  ]) (lib.attrNames vmLib.getAllVMs);
  dirGroup = name: vm: if vm.vmmSandbox then "vm-${name}" else "microvm";
in {
  systemd.tmpfiles.settings."10-microvm"."${stateDir}".d = lib.mkForce {
    user = "root";
    group = "root";
    mode = "0755";
  };
  # Only existing VM directories (z, not d): `microvm -c` refuses to create a
  # VM whose directory already exists. Group: the VM's own VMM user's where
  # that is sandboxed (microvm-sandbox.nix), so it needs no shared group;
  # microvm (the shared microvm user) otherwise.
  systemd.tmpfiles.settings."11-microvm-confine" = lib.mapAttrs' (name: vm:
    lib.nameValuePair "${stateDir}/${name}" {
      z = { user = "root"; group = dirGroup name vm; mode = "1770"; };
    }) vmLib.getAllVMs;

  # microvm.nix runs this as the microvm user, which leaves booted (whose
  # bin/tap-down root runs) the VMM's.
  systemd.services."microvm-set-booted@".serviceConfig = {
    User = lib.mkForce "root";
    Group = lib.mkForce "root";
  };

  # Existing pointers from before: hand them to root (without following them),
  # but only those that point into the Nix store. Anything else in their place
  # (a VMM could have swapped them before this module) is moved aside, so the
  # VM fails to start instead of root running it. Every VM directory, also
  # those of VMs no longer in the registry. Ordered before each VM's units, not
  # just microvms.target: those start on their own.
  systemd.services.microvm-confine-pointers = {
    description = "Make MicroVM runner pointers root's";
    wantedBy = [ "multi-user.target" ] ++ vmUnits;
    after = [ "systemd-tmpfiles-setup.service" ];
    before = [ "microvms.target" ] ++ vmUnits;
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.coreutils pkgs.getent ];
    script = ''
      for d in ${stateDir}/*/; do
        [ -L "''${d%/}" ] && continue
        n=$(basename "$d"); g=microvm
        if getent group "vm-$n" >/dev/null; then g="vm-$n"; fi
        chown root:"$g" "$d"; chmod 1770 "$d"
        for f in ${lib.concatStringsSep " " storeLinks}; do
          p=$d$f
          [ -e "$p" ] || [ -L "$p" ] || continue
          t=$(readlink "$p" || true)
          if [ -L "$p" ] && [[ "$t" == /nix/store/* ]]; then
            chown -h root:root "$p"
          else
            mv -f "$p" "$p.untrusted"; chown -h root:root "$p.untrusted"
            echo "<3>$n/$f is not a link into /nix/store ($t), moved to $f.untrusted"
          fi
        done
        if [ -e "$d/flake" ]; then chown -h root:root "$d/flake"; fi
      done
    '';
  };
}
