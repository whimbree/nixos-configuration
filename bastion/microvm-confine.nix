{ config, lib, pkgs, ... }:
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
  allowedFlake = "git+file:///etc/nixos";
  verified = {
    requires = [ "microvm-verify@%i.service" ];
    after = [ "microvm-verify@%i.service" ];
  };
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
  # bin/tap-down root runs) the VMM's. It copies current to booted: only
  # after current is checked.
  systemd.services."microvm-set-booted@" = verified // {
    serviceConfig = {
      User = lib.mkForce "root";
      Group = lib.mkForce "root";
    };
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
          t=$(realpath -e "$p" 2>/dev/null || readlink "$p" || true)
          if [ -L "$p" ] && [[ "$t" =~ ^/nix/store/[0-9a-z]{32}-[^/]+$ ]]; then
            chown -h root:root "$p"
          else
            mv -f "$p" "$p.untrusted"; chown -h root:root "$p.untrusted"
            echo "<3>$n/$f is not a link into /nix/store ($t), moved to $f.untrusted"
          fi
        done
        # The flake microvm -u builds from: only this repository.
        if [ -e "$d/flake" ] || [ -L "$d/flake" ]; then
          if [ -f "$d/flake" ] && [ ! -L "$d/flake" ] \
             && [ "$(cat "$d/flake")" = ${lib.escapeShellArg allowedFlake} ]; then
            chown root:root "$d/flake"; chmod 0644 "$d/flake"
          else
            mv -f "$d/flake" "$d/flake.untrusted"; chown -h root:root "$d/flake.untrusted"
            echo "<3>$n/flake is not ${allowedFlake}, moved to flake.untrusted"
          fi
        fi
      done
    '';
  };

  # Checked before every start of a VM's VMM and root units, so they fail
  # closed: the pointers root acts on must be root's and resolve to a valid
  # store path holding a MicroVM runner. Not a lasting unit (no
  # RemainAfterExit), so a switch that changes it restarts no VM.
  systemd.services."microvm-verify@" = {
    description = "Check MicroVM '%i' runner pointers";
    # After the cleanup, but not requiring it: it stays active, and a switch
    # restarting it would take every VM down through this unit. The checks
    # below stand on their own.
    wants = [ "microvm-confine-pointers.service" ];
    after = [ "microvm-confine-pointers.service" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.coreutils config.nix.package ];
    scriptArgs = "%i";
    script = ''
      d=${stateDir}/$1
      fail() { echo "<2>$1: $2" >&2; exit 1; }
      { [ -d "$d" ] && [ ! -L "$d" ]; } || fail "$1" "no VM directory"
      [ "$(stat -c %u "$d")" = 0 ] || fail "$1" "VM directory is not root's"
      for f in current booted; do
        p=$d/$f
        if [ "$f" = booted ] && [ ! -e "$p" ] && [ ! -L "$p" ]; then continue; fi
        [ -L "$p" ] || fail "$1" "$f is not a symlink"
        [ "$(stat -c %u "$p")" = 0 ] || fail "$1" "$f is not root's"
        t=$(realpath -e "$p") || fail "$1" "$f dangles"
        # Straight to the store (microvm -c/-u: nix build -o current;
        # set-booted copies its target), no path in between.
        [ "$(readlink "$p")" = "$t" ] || fail "$1" "$f -> $(readlink "$p") is not a direct store link"
        # This VM's runner, by its derivation name.
        [[ "$t" =~ ^/nix/store/[0-9a-z]{32}-microvm-(firecracker|crosvm|cloud-hypervisor|qemu)-"$1"$ ]] \
          || fail "$1" "$f -> $t is not $1's MicroVM runner"
        nix-store --check-validity "$t" 2>/dev/null || fail "$1" "$f -> $t is not a valid store path"
        [ -x "$t/bin/microvm-run" ] || fail "$1" "$f -> $t is not a MicroVM runner"
      done
    '';
  };
  systemd.services."microvm@" = verified;
  systemd.services."microvm-tap-interfaces@" = verified;
  systemd.services."microvm-macvtap-interfaces@" = verified;
  systemd.services."microvm-pci-devices@" = verified;
  systemd.services."microvm-virtiofsd@" = verified;

  # Only root and admins may add to the store: a "valid store path" is then
  # one they built, not one a VMM user placed.
  nix.settings.allowed-users = [ "root" "@wheel" ];
}
