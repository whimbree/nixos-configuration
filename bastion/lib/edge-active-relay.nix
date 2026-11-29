# Which relay should carry the traffic (edge.nix, `standby` and `failover`):
# the primary, unless it has failed `failover.after` checks in a row and the
# standby answers; back to the primary once it has passed as many in a row
# (or at once, if the standby is down too). A check is a ping to the relay's
# tunnel address: the tunnel is up and the relay alive.
#
# One script for both deciders, so they agree: bastion steers the VMs'
# outbound traffic with it (bastion/edge.nix), the gateway's DDNS publishes
# the chosen relay (bastion/hosts/t0/gateway.nix). Each keeps its own state.
#
#   edge-active-relay <state dir>    prints "primary" or "standby"
{ pkgs, edge }:
pkgs.writeShellScript "edge-active-relay" ''
  set -euo pipefail
  PATH=${pkgs.lib.makeBinPath [ pkgs.iputils pkgs.coreutils ]}
  dir=$1
  mkdir -p "$dir"
  after=${toString edge.failover.after}

  up() { ping -c1 -W2 "$1" >/dev/null 2>&1 || ping -c1 -W2 "$1" >/dev/null 2>&1; }
  get() { cat "$dir/$1" 2>/dev/null || echo "$2"; }

  active=$(get active primary)
  fails=$(get fails 0)
  oks=$(get oks 0)

  if up ${edge.tunnel.relay.ip}; then
    fails=0; oks=$((oks + 1)); primary=1
  else
    fails=$((fails + 1)); oks=0; primary=0
  fi

  if [ "$active" = primary ]; then
    if [ "$fails" -ge "$after" ] && up ${edge.standby.tunnel.relay.ip}; then
      active=standby
      echo "primary relay failed $fails checks; switching to the standby" >&2
    fi
  else
    if [ "$oks" -ge "$after" ]; then
      active=primary
      echo "primary relay back for $oks checks; switching back" >&2
    elif [ "$primary" = 1 ] && ! up ${edge.standby.tunnel.relay.ip}; then
      active=primary
      echo "standby relay down, primary up; switching back" >&2
    fi
  fi

  echo "$active" > "$dir/active"
  echo "$fails" > "$dir/fails"
  echo "$oks" > "$dir/oks"
  echo "$active"
''
