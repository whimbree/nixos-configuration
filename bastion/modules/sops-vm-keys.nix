# Deterministic per-MicroVM age keys, derived on the host from one shared seed.
#
# For every VM flagged `sops = true` in vm-registry.nix a derive-vm-key-<vm>.service
# builds /persist/etc/sops/vm-keys/<vm>.img, holding the HKDF-derived age identity,
# just before microvm@<vm>.service starts. Because derivation is deterministic, a
# lost/deleted image rebuilds to the same identity (self-heal); only the single
# seed (secrets/microvm-key-seed.yaml) needs backing up.
#
# The seed is NOT kept decrypted on disk. Each derive unit decrypts it on demand,
# in memory, using bastion's ssh host key (converted to an age identity with
# ssh-to-age) -- so no standing /run/secrets/microvm-key-seed plaintext exists. The
# plaintext only lives in the unit's process for the moment it builds the image.
#
# Post-quantum keys: once secrets/microvm-key-seed-pq.yaml exists (a separate
# seed, encrypted only to post-quantum recipients and decrypted with bastion's
# own age key, modules/sops-host-key.nix), each image also holds the VM's
# post-quantum identity, derived from that seed. key.txt then has two lines;
# sops tries every identity in it.
#
# See docs/sops-microvm-key-image.md.
{ lib, pkgs, ... }:
let
  vmLib = import ../lib/vm-lib.nix { inherit lib; };
  sopsVMs = lib.filterAttrs (_n: v: v.sops or false) vmLib.getAllVMs;
  # Readable only by its own VMM where that runs as its own user
  # (bastion/microvm-sandbox.nix); otherwise by the shared microvm group.
  keyGroup = vmName: if vmLib.getAllVMs.${vmName}.vmmSandbox then "vm-${vmName}" else "microvm";

  seedFile = ../../secrets/microvm-key-seed.yaml;
  sshHostKey = "/etc/ssh/ssh_host_ed25519_key";
  seedPqFile = ../../secrets/microvm-key-seed-pq.yaml;
  hasPq = builtins.pathExists seedPqFile;
  hostAgeKey = "/persist/etc/sops/age.key";

  # Wraps the shared derivation helper. Reads the base64 seed on stdin, prints
  # the age identity (or --pub for the recipient).
  deriveAgeKey = pkgs.writeShellApplication {
    name = "derive-age-key";
    runtimeInputs = [ pkgs.python3 pkgs.age ];
    text = ''exec python3 ${../lib/derive-age-key.py} "$@"'';
  };

  # Decrypt the seed on demand using bastion's ssh host key (no standing plaintext).
  # Prints the base64 seed on stdout; callers pipe it into derive-age-key.
  decryptSeed = pkgs.writeShellApplication {
    name = "decrypt-microvm-key-seed";
    runtimeInputs = [ pkgs.ssh-to-age pkgs.sops ];
    text = ''
      SOPS_AGE_KEY="$(ssh-to-age -private-key -i ${sshHostKey})" \
        sops -d --extract '["microvm-key-seed"]' ${seedFile}
    '';
  };

  # The same for the post-quantum seed, with bastion's own age key.
  decryptSeedPq = pkgs.writeShellApplication {
    name = "decrypt-microvm-key-seed-pq";
    runtimeInputs = [ pkgs.sops ];
    text = ''
      SOPS_AGE_KEY_FILE=${hostAgeKey} \
        sops -d --extract '["microvm-key-seed"]' ${seedPqFile}
    '';
  };

  # Convenience for authoring on bastion: derive a VM's pubkey straight from the
  # on-demand-decrypted seed (--pq: its post-quantum one). On a workstation, use
  # scripts/sops-vm-pubkey instead (decrypts via your admin key).
  sopsVmPubkey = pkgs.writeShellApplication {
    name = "sops-vm-pubkey";
    runtimeInputs = [ deriveAgeKey decryptSeed ] ++ lib.optional hasPq decryptSeedPq;
    text = ''
      if [ "''${1:-}" = --pq ]; then
        vm="''${2:?usage: sops-vm-pubkey [--pq] <vm>}"
        decrypt-microvm-key-seed-pq | derive-age-key --pub --pq "$vm"
      else
        vm="''${1:?usage: sops-vm-pubkey [--pq] <vm>}"
        decrypt-microvm-key-seed | derive-age-key --pub "$vm"
      fi
    '';
  };
in {
  environment.systemPackages = [ deriveAgeKey decryptSeed sopsVmPubkey ]
    ++ lib.optional hasPq decryptSeedPq;

  systemd.services = lib.mapAttrs' (vmName: _vm:
    lib.nameValuePair "derive-vm-key-${vmName}" {
      description = "Derive + build sops age key image for MicroVM ${vmName}";
      # Runs at each start of its VM (which requires it, so a failure keeps
      # the VM down), then is inactive again: a lasting unit that a switch
      # restarts would take its VM down with it (Requires): a change here
      # would stop every sops VM. restartIfChanged: also not for instances
      # still lasting from before.
      before = [ "microvm@${vmName}.service" ];
      requiredBy = [ "microvm@${vmName}.service" ];
      restartIfChanged = false;
      unitConfig.RequiresMountsFor = "/persist";
      serviceConfig = {
        Type = "oneshot";
      };
      path = [ deriveAgeKey decryptSeed pkgs.e2fsprogs pkgs.coreutils ]
        ++ lib.optional hasPq decryptSeedPq;
      script = ''
        set -euo pipefail
        img=/persist/etc/sops/vm-keys/${vmName}.img
        dir=$(dirname "$img")
        install -d -m 0750 -o root -g microvm "$dir"

        # Decrypt the seed in memory and derive this VM's key (and its
        # post-quantum one). The plaintext seeds never touch disk.
        want=$(decrypt-microvm-key-seed | derive-age-key ${vmName})
        ${lib.optionalString hasPq ''
          want="$want"$'\n'"$(decrypt-microvm-key-seed-pq | derive-age-key --pq ${vmName})"
        ''}

        # If the image already holds the derived key, do nothing. Read the file
        # straight out of the ext4 image without mounting it.
        if [ -f "$img" ]; then
          have=$(debugfs -R "cat key.txt" "$img" 2>/dev/null | tr -d '\0\n' || true)
          if [ "$have" = "$(printf '%s' "$want" | tr -d '\n')" ]; then
            echo "key image for ${vmName} up to date"
            chown root:${keyGroup vmName} "$img"; chmod 0440 "$img"
            exit 0
          fi
          echo "key image for ${vmName} stale or unreadable, rebuilding"
        fi

        stage=$(mktemp -d)
        trap 'rm -rf "$stage"' EXIT
        printf '%s\n' "$want" > "$stage/key.txt"
        chmod 0400 "$stage/key.txt"

        tmp="$dir/.${vmName}.img.tmp"
        rm -f "$tmp"
        truncate -s 16M "$tmp"
        # Populate the filesystem from the staging dir without a loop mount.
        # ext4 labels cap at 16 bytes; truncate Nix-side so this image and
        # the guest's by-label fstab entry always agree (mke2fs would
        # otherwise truncate silently while the fstab kept the long name —
        # bites any VM name longer than 11 chars, e.g. forgejo-runner,
        # observability).
        mke2fs -t ext4 -q -L "${lib.substring 0 16 "sops-${vmName}"}" -d "$stage" "$tmp"
        chown root:${keyGroup vmName} "$tmp"
        chmod 0440 "$tmp"
        mv -f "$tmp" "$img"
        echo "built key image for ${vmName}"
      '';
    }) sopsVMs;
}
