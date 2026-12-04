#!/usr/bin/env bash
# Acceptance tests for the MicroVM confinement on bastion
# (bastion/microvm-confine.nix, bastion/microvm-sandbox.nix): mostly negative
# tests, i.e. what must NOT be possible. Run as root after each rebuild that
# touches microvm.nix, systemd or the kernel:
#
#   sudo bash scripts/vmm-acceptance.sh            # no VM restarts
#   sudo bash scripts/vmm-acceptance.sh --restart  # first restart the test VMs
#
# Exit status: 0 if every check passed (skips are listed separately), else 1.
set -uo pipefail

SANDBOXED=blog          # a VM with vmmSandbox = true
LEGACY=airvpn-usa       # a VM still on the shared microvm user
STATE=/var/lib/microvms
fails=0 passes=0 skips=0
pass() { printf '  PASS  %s\n' "$*"; passes=$((passes + 1)); }
fail() { printf '  FAIL  %s\n' "$*"; fails=$((fails + 1)); }
skip() { printf '  SKIP  %s\n' "$*"; skips=$((skips + 1)); }
# Everything the tests create; removed on any exit. Never a real VM's files.
scratch=()
cleanup() { for x in "${scratch[@]}"; do rm -rf -- "$x"; done; }
trap cleanup EXIT
# Run a command as a user, outside any VM unit.
as() { local u=$1; shift; runuser -u "$u" -- "$@"; }
can_open() { as "$1" sh -c "exec 3<>'$2'" 2>/dev/null; }
can_read() { as "$1" head -c1 "$2" >/dev/null 2>&1; }

[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }

if [ "${1:-}" = --restart ]; then
  echo "== restarting $SANDBOXED and $LEGACY"
  systemctl restart "microvm@$SANDBOXED" "microvm@$LEGACY"
  sleep 30
fi

echo "== 1. VMs run with their intended identities"
for v in "$SANDBOXED" "$LEGACY"; do
  if [ "$(systemctl is-active "microvm@$v")" = active ]; then pass "$v active"; else fail "$v not active"; fi
done
check_ids() { # vm, user, primary group
  local pid; pid=$(systemctl show "microvm@$1" -p MainPID --value)
  [ "$pid" -gt 0 ] 2>/dev/null || { fail "$1 has no main process"; return; }
  local uid gid groups kvm
  uid=$(awk '/^Uid:/{print $2}' "/proc/$pid/status")
  gid=$(awk '/^Gid:/{print $2}' "/proc/$pid/status")
  groups=$(awk '/^Groups:/{$1=""; print}' "/proc/$pid/status")
  kvm=$(getent group kvm | cut -d: -f3)
  [ "$uid" = "$(id -u "$2")" ] && pass "$1 runs as $2" || fail "$1 runs as uid $uid, not $2"
  [ "$gid" = "$(getent group "$3" | cut -d: -f3)" ] && pass "$1 primary group $3" || fail "$1 primary gid $gid, not $3"
  [[ " $groups " == *" $kvm "* ]] && pass "$1 has kvm (from its unit)" || fail "$1 lacks kvm"
}
check_ids "$SANDBOXED" "vm-$SANDBOXED" "vm-$SANDBOXED"
check_ids "$LEGACY" microvm microvm
pid=$(systemctl show "microvm@$SANDBOXED" -p MainPID --value)
if [ "$(awk '/^NoNewPrivs:/{print $2}' "/proc/$pid/status")" = 1 ] \
   && [ "$(awk '/^CapEff:/{print $2}' "/proc/$pid/status")" = 0000000000000000 ]; then
  pass "$SANDBOXED: no new privileges, no capabilities"
else fail "$SANDBOXED: has capabilities or may gain privileges"; fi

echo "== 2. Only VM units open the KVM devices"
kvmgid=$(getent group kvm | cut -d: -f3)
[ -z "$(getent group kvm | cut -d: -f4)" ] && pass "kvm has no members" || fail "kvm members: $(getent group kvm | cut -d: -f4)"
prim=$(getent passwd | awk -F: -v g="$kvmgid" '$4 == g {print $1}')
[ -z "$prim" ] && pass "no account has kvm as primary group" || fail "kvm primary group of: $prim"
for dev in /dev/kvm /dev/vhost-net /dev/vhost-vsock; do
  [ "$(stat -c '%a %U:%G' "$dev")" = "660 root:kvm" ] && pass "$dev 0660 root:kvm" || fail "$dev is $(stat -c '%a %U:%G' "$dev")"
  acl=$(getfacl -cp "$dev" 2>/dev/null | grep -E '^(user|group):[^:]+:' || true)
  [ -z "$acl" ] && pass "$dev no extra ACL entries" || fail "$dev ACL: $acl"
  for u in bree nobody microvm "vm-$SANDBOXED"; do
    can_open "$u" "$dev" && fail "$u opens $dev outside a VM unit" || pass "$u cannot open $dev"
  done
done

echo "== 3. $SANDBOXED's VMM cannot reach other guests' disks or credentials"
own=("/persist/etc/sops/vm-keys/$SANDBOXED.img" "/services/$SANDBOXED.img")
for f in /services/*.img /microvms/*/*.img /blockchain/*.img /persist/etc/sops/vm-keys/*.img; do
  [ -e "$f" ] || continue
  [[ " ${own[*]} " == *" $f "* ]] && continue
  can_read "vm-$SANDBOXED" "$f" && fail "vm-$SANDBOXED reads $f" || pass "vm-$SANDBOXED cannot read $f"
done
can_read "vm-$SANDBOXED" "/persist/etc/sops/vm-keys/$SANDBOXED.img" && pass "vm-$SANDBOXED reads its own key" || fail "vm-$SANDBOXED cannot read its own key"
root=/proc/$pid/root
for p in /microvms /services /blockchain /home /etc/nixos /var/lib/microvms/gateway; do
  [ -e "$root$p" ] && fail "$SANDBOXED's VMM sees $p" || pass "$SANDBOXED's VMM does not see $p"
done
keys=$(ls "$root/persist/etc/sops/vm-keys/" 2>/dev/null | tr '\n' ' ')
[ "$keys" = "$SANDBOXED.img " ] && pass "$SANDBOXED's VMM sees only its own key" || fail "$SANDBOXED's VMM sees keys: $keys"

echo "== 4. VMM identities cannot change root's runner pointers"
# Real state, read only.
for v in "$SANDBOXED" "$LEGACY"; do
  [ "$(stat -c '%U %a' "$STATE/$v")" = "root 1770" ] && pass "$v directory root's, sticky 1770" || fail "$v directory is $(stat -c '%U %a' "$STATE/$v")"
  for p in current booted flake; do
    [ -e "$STATE/$v/$p" ] || [ -L "$STATE/$v/$p" ] || { skip "$v/$p absent"; continue; }
    [ "$(stat -c %U "$STATE/$v/$p")" = root ] && pass "$v/$p root's" || fail "$v/$p is $(stat -c %U "$STATE/$v/$p")'s"
  done
done
# The mechanism, on a copy: same ownership and mode, never the real pointers.
m=$(mktemp -d /tmp/zz-acceptance.XXXXXX); scratch+=("$m"); chmod 0755 "$m"
install -d -m 1770 -o root -g "vm-$SANDBOXED" "$m/vm"; ln -s /nix/store "$m/vm/current"
as "vm-$SANDBOXED" touch "$m/vm/socket" 2>/dev/null && pass "vm-$SANDBOXED can create its own files (control)" || fail "vm-$SANDBOXED cannot create files in its directory"
as "vm-$SANDBOXED" ln -sfn /tmp "$m/vm/current" 2>/dev/null && fail "vm-$SANDBOXED replaced a root pointer" || pass "vm-$SANDBOXED cannot replace a root pointer"
as "vm-$SANDBOXED" rm -f "$m/vm/current" 2>/dev/null && fail "vm-$SANDBOXED removed a root pointer" || pass "vm-$SANDBOXED cannot remove a root pointer"
[ "$(readlink "$m/vm/current")" = /nix/store ] && pass "pointer unchanged" || fail "pointer changed"

echo "== 5. The check rejects invalid runner pointers"
# The installed script, run on a scratch state directory under the real VM
# name, so each check is tested on its own (not just the name check).
script=$(systemctl show "microvm-verify@$SANDBOXED" -p ExecStart --value | grep -oE '/nix/store/[^ ;]+-start' | head -1)
real=$(readlink "$STATE/$SANDBOXED/current")
other=$(readlink "$STATE/$LEGACY/current")
nonrunner=$(readlink -f "$(command -v bash)" | cut -d/ -f1-4)
s=$(mktemp -d /tmp/zz-acceptance.XXXXXX); scratch+=("$s")
sed "s|/var/lib/microvms|$s|g" "$script" > "$s/verify"
case_() { # expect(pass|reject), description, setup...
  local want=$1 what=$2; shift 2
  rm -rf "${s:?}/$SANDBOXED"; install -d -m 1770 -o root -g "vm-$SANDBOXED" "$s/$SANDBOXED"
  ( cd "$s/$SANDBOXED" && eval "$*" )
  if bash "$s/verify" "$SANDBOXED" >/dev/null 2>&1; then got=pass; else got=reject; fi
  [ "$got" = "$want" ] && pass "$want: $what" || fail "expected $want, got $got: $what"
}
case_ pass   "$SANDBOXED's own runner (control)"   "ln -s '$real' current"
case_ pass   "own runner, booted too (control)"     "ln -s '$real' current; ln -s '$real' booted"
case_ reject "pointer to /tmp"                       "ln -s /tmp current"
case_ reject "another VM's runner"                   "ln -s '$other' current"
case_ reject "store path that is no runner"          "ln -s '$nonrunner' current"
case_ reject "indirect link"                         "ln -s '$real' hop; ln -s '$s/$SANDBOXED/hop' current"
case_ reject "pointer not root's"                    "ln -s '$real' current; chown -h vm-$SANDBOXED current"
case_ reject "VM directory not root's"               "ln -s '$real' current; chown vm-$SANDBOXED ."
case_ reject "valid current, invalid booted"         "ln -s '$real' current; ln -s /tmp booted"
case_ reject "dangling pointer"                      "ln -s /nix/store/00000000000000000000000000000000-microvm-firecracker-$SANDBOXED current"
case_ reject "no current at all"                     "true"
# The real unit, on the real directory: accepts the real runner.
systemctl start "microvm-verify@$SANDBOXED" && pass "real unit accepts $SANDBOXED (control)" || fail "real unit rejects $SANDBOXED"

echo "== 5b. A failed check stops what depends on it"
t=zz-acceptance-$$; d=$STATE/$t; scratch+=("$d")
install -d -m 1770 -o root -g microvm "$d"; ln -s /tmp "$d/current"
dep() { # verify instance, marker
  rm -f "$2"
  systemd-run --quiet --wait --collect --unit="zz-acceptance-dep-$$-$RANDOM" \
    -p Requires="microvm-verify@$1.service" -p After="microvm-verify@$1.service" \
    touch "$2" >/dev/null 2>&1
  [ -e "$2" ]
}
mk=/run/zz-acceptance-$$; scratch+=("$mk")
dep "$t" "$mk" && fail "dependent ran despite a failed check" || pass "dependent did not run after a failed check"
dep "$SANDBOXED" "$mk" && pass "dependent ran after a passed check (control)" || fail "dependent did not run after a passed check"
for u in microvm@ microvm-tap-interfaces@ microvm-set-booted@ microvm-macvtap-interfaces@ microvm-pci-devices@ microvm-virtiofsd@; do
  systemctl show "${u}$SANDBOXED" -p Requires --value | grep -q "microvm-verify@$SANDBOXED.service" \
    && pass "${u} requires the check" || fail "${u} does not require the check"
done
systemctl show "microvm@$SANDBOXED" -p Requires --value | grep -q "microvm-sandbox-own@$SANDBOXED" \
  && pass "microvm@$SANDBOXED requires the handover" || fail "microvm@$SANDBOXED does not require the handover"

echo "== 5c. The sandbox is in force on the running VMM"
s_=$(awk '/^Seccomp:/{print $2}' "/proc/$pid/status"); n_=$(awk '/^Seccomp_filters:/{print $2}' "/proc/$pid/status")
[ "$s_" = 2 ] && pass "seccomp filtering on ($n_ filters: systemd's and Firecracker's)" || fail "seccomp mode $s_"
find "/proc/$pid/fd" -lname /dev/kvm 2>/dev/null | grep -q . && pass "VMM holds /dev/kvm (control: authorized access works)" || fail "VMM has no /dev/kvm open"
prop() { systemctl show "microvm@$SANDBOXED" -p "$1" --value; }
[ "$(prop RestrictAddressFamilies)" = AF_UNIX ] && pass "only AF_UNIX sockets" || fail "address families: $(prop RestrictAddressFamilies)"
[ "$(prop DevicePolicy)" = closed ] && pass "DevicePolicy closed" || fail "DevicePolicy $(prop DevicePolicy)"
[ "$(prop PrivateNetwork)" = no ] && [ -n "$(prop IPAddressDeny)" ] && pass "no IP traffic (IPAddressDeny)" || fail "IPAddressDeny unset"
grep -qvE ' (/dev/kvm|/dev/net|/dev/null|/dev/zero|/dev/full|/dev/random|/dev/urandom|/dev/tty|/dev/ptmx|/dev/pts|/dev/shm|/dev/mqueue|/dev/hugepages|/dev/stdin|/dev/stdout|/dev/stderr|/dev/fd|/dev/core|/dev/log)$' \
  <(ls "$root/dev" | sed 's|^| /dev/|') && fail "VMM sees extra devices: $(ls "$root/dev" | tr '\n' ' ')" || pass "VMM sees only the allowed devices"
echo "== 6. Nix daemon access"
as wheatley-deploy nix --extra-experimental-features nix-command store info >/dev/null 2>&1 \
  && pass "wheatley-deploy can use the nix-daemon" || fail "wheatley-deploy cannot use the nix-daemon"
for u in microvm "vm-$SANDBOXED" nobody; do
  as "$u" nix --extra-experimental-features nix-command store info >/dev/null 2>&1 \
    && fail "$u can use the nix-daemon" || pass "$u cannot use the nix-daemon"
done

echo "== 7. systemd's exposure score for $SANDBOXED"
systemd-analyze security "microvm@$SANDBOXED" --no-pager 2>/dev/null | tail -1

echo
echo "$passes passed, $fails failed, $skips skipped"
[ "$fails" = 0 ] && echo "ALL PASSED" || echo "FAILED"
exit $(( fails > 0 ? 1 : 0 ))
