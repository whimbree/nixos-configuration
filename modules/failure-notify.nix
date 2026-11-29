{ config, lib, pkgs, ... }:

# Sends a unit's result to ntfy. Units opt in with
#   unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
# (and OnSuccess= for a success report). nixos-upgrade and sanoid are
# hooked up here for every host that imports this module.
#
# Each host has its own publish-only token, stored as ntfy_token in its sops
# file. To create one, on wheatley:
#   ntfy user add <host>
#   ntfy access <host> monitoring write-only
#   ntfy token add <host>        # prints tk_...
# then `sops secrets/<host>.yaml` and set ntfy_token.
let
  url = config.homelab.failureNotify.url;
  host = config.networking.hostName;
  hook = [ "ntfy-unit-result@%n.service" ];

  # systemd withholds the MONITOR_* variables when the same unit is listed in
  # both OnSuccess= and OnFailure= (it sees two trigger candidates), so read
  # the finished unit's Result and InvocationID directly; both persist after
  # it deactivates.
  ntfyUnitResult = pkgs.writeShellApplication {
    name = "ntfy-unit-result";
    runtimeInputs = [ pkgs.curl pkgs.systemd pkgs.coreutils pkgs.gnused pkgs.gnugrep ];
    text = ''
      unit="$1"
      result="''${MONITOR_SERVICE_RESULT:-$(systemctl show -P Result "$unit")}"
      invocation="''${MONITOR_INVOCATION_ID:-$(systemctl show -P InvocationID "$unit")}"
      log=$(journalctl "_SYSTEMD_INVOCATION_ID=$invocation" -o cat --no-pager || true)

      # Chatty jobs (syncoid) log a line per snapshot, which pushed the actual
      # error out of a plain tail. So: a failure shows its error lines first,
      # then the last lines that aren't progress chatter.
      # Also dropped: nologin's line each time a tool runs a service user's
      # login shell (syncoid does), which is noise, not a login attempt.
      quiet=$(grep -vE '^(INFO|DEBUG):|^Attempted login by UNKNOWN' <<<"$log" || true)
      # systemd's own account of the failure ("State 'stop-post' timed out",
      # "Main process exited, code=killed"); logged under INVOCATION_ID
      # without the underscore, so not part of $log.
      manager=$(journalctl "INVOCATION_ID=$invocation" "UNIT=$unit" -o cat --no-pager 2>/dev/null \
        | grep -E 'timed out|exited|Killing|Failed with|status=' | tail -n 4 || true)
      errors=$(grep -iE 'critical|error|cannot|fail|denied|refused|timed out|no such|not found|killed' <<<"$quiet" \
        | grep -vE '^(WARNING|NOTE):' | tail -n 8 | cut -c1-300 || true)

      # Some jobs print a summary block starting at "Total:".
      if summary=$(sed -n '/^Total:/,$p' <<<"$log") && [[ -n "$summary" ]]; then
        body="$summary"
      elif [[ "$result" != success && -n "$errors" ]]; then
        body="$errors"
      elif [[ -n "$quiet" ]]; then
        body=$(tail -n 15 <<<"$quiet")
      else
        body=$(tail -n 15 <<<"$log")
      fi
      if [[ "$result" != success ]]; then
        if [[ -n "$manager" ]]; then
          body="systemd: $manager"$'\n\n'"''${body:-(no log output)}"
        fi
        body="''${body:-(no log output)}"$'\n\n'"Full log: journalctl _SYSTEMD_INVOCATION_ID=$invocation"
      fi

      if [[ "$result" == success ]]; then
        title="${host}: $unit succeeded"
        priority=default
        tags=white_check_mark
      else
        title="${host}: $unit failed ($result)"
        priority=high
        tags=rotating_light
      fi

      curl -fsS --retry 3 --max-time 30 \
        -H "Authorization: Bearer $(<"$CREDENTIALS_DIRECTORY/ntfy-token")" \
        -H "Title: $title" \
        -H "Priority: $priority" \
        -H "Tags: $tags" \
        --data-binary "''${body:-(no log output)}" \
        ${url}
    '';
  };
in {
  options.homelab.failureNotify.url = lib.mkOption {
    type = lib.types.str;
    default = "https://ntfy.whimsical.cloud/monitoring";
    description = "The ntfy topic URL failure notices and reminders are posted to.";
  };

  config = {
    sops.secrets.ntfy_token = { };

    systemd.services."ntfy-unit-result@" = {
      description = "Send ntfy notification for %i";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe ntfyUnitResult} %i";
        LoadCredential = "ntfy-token:${config.sops.secrets.ntfy_token.path}";
        DynamicUser = true;
        # Reading other units' journal entries needs systemd-journal membership.
        SupplementaryGroups = [ "systemd-journal" ];
      };
    };

    # Upgrades install new kernels but nothing reboots into them (bastion's
    # LUKS passphrase rules out unattended reboots), so remind daily until it's
    # done. A reminder, not an alarm: normal priority, its own tag. The job
    # only fails (and so raises a 🚨 alert) if the check or the send breaks.
    systemd.services.reboot-needed = {
      description = "Remind to reboot when the running kernel isn't the installed one";
      startAt = "*-*-* 12:00:00";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.OnFailure = hook;
      path = [ pkgs.curl pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        LoadCredential = "ntfy-token:${config.sops.secrets.ntfy_token.path}";
      };
      script = ''
        set -euo pipefail
        # Kernel version of a system, e.g. 6.18.64.
        version() { ls "$1/kernel-modules/lib/modules"; }
        running=$(version /run/booted-system)
        installed=$(version /run/current-system)

        if [ "$running" != "$installed" ]; then
          title="${host}: reboot for kernel $installed"
          body="Running $running, installed $installed. Reboot ${host} when convenient."
        else
          same=1
          for part in kernel initrd kernel-modules; do
            [ "$(readlink -f /run/booted-system/$part)" = "$(readlink -f /run/current-system/$part)" ] || same=0
          done
          if [ "$same" -eq 1 ]; then
            echo "running the installed kernel ($running)"
            exit 0
          fi
          title="${host}: reboot for a rebuilt kernel or initrd"
          body="Still $running, but the kernel, initrd or modules were rebuilt. Reboot ${host} when convenient."
        fi

        echo "$body"
        curl -fsS --retry 3 --max-time 30 \
          -H "Authorization: Bearer $(<"$CREDENTIALS_DIRECTORY/ntfy-token")" \
          -H "Title: $title" \
          -H "Priority: default" \
          -H "Tags: hourglass_flowing_sand" \
          --data-binary "$body" \
          ${url} >/dev/null
      '';
    };

    systemd.services.nixos-upgrade = lib.mkIf config.system.autoUpgrade.enable {
      unitConfig.OnFailure = hook;
    };
    systemd.services.sanoid = lib.mkIf config.services.sanoid.enable {
      unitConfig.OnFailure = hook;
    };
  };
}
