#!/usr/bin/env bash
# Acceptance tests for the MicroVM confinement on bastion
# (bastion/microvm-confine.nix, bastion/microvm-sandbox.nix): mostly negative
# tests, i.e. what must NOT be possible. Run as root after each rebuild that
# touches microvm.nix, systemd or the kernel, and after a reboot:
#
#   sudo bash scripts/vmm-acceptance.sh            # no VM restarts
#   sudo bash scripts/vmm-acceptance.sh --restart  # first restart the test VMs
#
# Results: PASS (invariant holds), FAIL (invariant broken), ERROR (the test
# itself could not decide: missing tool, failed setup, unexpected message),
# SKIP (optional item absent). Behavioural tests try the forbidden action;
# CONFIG tests read the effective settings (marked as such).
# Exit status: 0 only if nothing failed and nothing was inconclusive.
#
# Values read from the system (pointer targets, paths) are never evaluated
# as shell code: they are checked against a store-path pattern and passed as
# single arguments.
set -uo pipefail

SANDBOXED=blog          # a VM with vmmSandbox = true
LEGACY=airvpn-usa       # a VM still on the shared microvm user
STATE=/var/lib/microvms
KEYS=/persist/etc/sops/vm-keys
STORE_RE='^/nix/store/[0-9a-z]{32}-[^/]+$'

fails=0 passes=0 errors=0 skips=0
pass()  { printf '  PASS   %s\n' "$*"; passes=$((passes + 1)); }
fail()  { printf '  FAIL   %s\n' "$*"; fails=$((fails + 1)); }
error() { printf '  ERROR  %s\n' "$*"; errors=$((errors + 1)); }
skip()  { printf '  SKIP   %s\n' "$*"; skips=$((skips + 1)); }
die()   { printf 'ABORT: %s\n' "$*"; exit 2; }

# Everything the tests create; removed on any exit. Never a real VM's files.
scratch=()
failed_units=()
cleanup() {
  local x
  for x in "${scratch[@]}"; do rm -rf -- "$x"; done
  for x in "${failed_units[@]}"; do systemctl reset-failed "$x" 2>/dev/null; done
}
trap cleanup EXIT
scratchdir() { # prints a new private scratch directory, registered for cleanup
  local d; d=$(mktemp -d /tmp/zz-acceptance.XXXXXX) || die "mktemp failed"
  scratch+=("$d"); printf '%s\n' "$d"
}

# Try something as a user, outside any VM unit, and classify the outcome:
# granted, denied (the kernel refused: EACCES/EPERM, or the given pattern),
# or error:<message> (anything else, e.g. a missing file or tool).
attempt() { # user, deny-pattern, command...
  local u=$1 re=$2; shift 2; local err
  if err=$(runuser -u "$u" -- "$@" 2>&1 >/dev/null); then echo granted; return; fi
  local pat="Permission denied|Operation not permitted"; [ -n "$re" ] && pat+="|$re"
  if [[ "$err" =~ $pat ]]; then echo denied
  else echo "error: ${err:0:160}"; fi
}
expect_denied() { # description, user, deny-pattern, command...
  local d=$1; shift; local r; r=$(attempt "$@")
  case $r in denied) pass "$d";; granted) fail "$d: allowed";; *) error "$d: $r";; esac
}
expect_granted() { # description, user, command...
  local d=$1 u=$2; shift 2; local r; r=$(attempt "$u" "" "$@")
  case $r in granted) pass "$d";; denied) fail "$d: denied";; *) error "$d: $r";; esac
}

[ "$(id -u)" = 0 ] || die "run as root"
for c in runuser getfacl systemd-run systemctl journalctl nsenter find stat awk getent \
         readlink realpath nix mktemp install sed grep; do
  command -v "$c" >/dev/null || die "missing tool: $c"
done

if [ "${1:-}" = --restart ]; then
  echo "== restarting $SANDBOXED and $LEGACY"
  systemctl restart "microvm@$SANDBOXED" "microvm@$LEGACY" || die "restart failed"
  for _ in $(seq 60); do
    [ "$(systemctl is-active "microvm@$SANDBOXED")" = active ] \
      && [ "$(systemctl is-active "microvm@$LEGACY")" = active ] && break
    sleep 1
  done
fi
for v in "$SANDBOXED" "$LEGACY"; do
  [ "$(systemctl is-active "microvm@$v")" = active ] || die "microvm@$v is not active"
done
pid=$(systemctl show "microvm@$SANDBOXED" -p MainPID --value)
lpid=$(systemctl show "microvm@$LEGACY" -p MainPID --value)
[ "${pid:-0}" -gt 0 ] && [ "${lpid:-0}" -gt 0 ] || die "no main process"
root=/proc/$pid/root

# Real pointer targets, used below as fixtures: must look like store paths
# before they are used at all.
real=$(readlink -- "$STATE/$SANDBOXED/current") || die "cannot read $SANDBOXED/current"
other=$(readlink -- "$STATE/$LEGACY/current") || die "cannot read $LEGACY/current"
[[ "$real" =~ $STORE_RE ]] || die "$SANDBOXED/current is not a store path: $real"
[[ "$other" =~ $STORE_RE ]] || die "$LEGACY/current is not a store path: $other"

echo "== 1. VMs run with their intended identities"
pass "$SANDBOXED and $LEGACY active"
check_ids() { # pid, vm, user, primary group
  local st=/proc/$1/status uid gid groups kvm
  uid=$(awk '/^Uid:/{print $2}' "$st"); gid=$(awk '/^Gid:/{print $2}' "$st")
  groups=$(awk '/^Groups:/{$1=""; print}' "$st"); kvm=$(getent group kvm | cut -d: -f3)
  [ "$uid" = "$(id -u "$3")" ] && pass "$2 runs as $3" || fail "$2 runs as uid $uid, not $3"
  [ "$gid" = "$(getent group "$4" | cut -d: -f3)" ] && pass "$2 primary group $4" || fail "$2 primary gid $gid, not $4"
  [[ " $groups " == *" $kvm "* ]] && pass "$2 has kvm (from its unit)" || fail "$2 lacks kvm"
}
check_ids "$pid" "$SANDBOXED" "vm-$SANDBOXED" "vm-$SANDBOXED"
check_ids "$lpid" "$LEGACY" microvm microvm
if [ "$(awk '/^NoNewPrivs:/{print $2}' "/proc/$pid/status")" = 1 ] \
   && [ "$(awk '/^CapEff:/{print $2}' "/proc/$pid/status")" = 0000000000000000 ] \
   && [ "$(awk '/^CapBnd:/{print $2}' "/proc/$pid/status")" = 0000000000000000 ]; then
  pass "$SANDBOXED: no capabilities (effective, bounding), no new privileges"
else fail "$SANDBOXED: has capabilities or may gain privileges"; fi

echo "== 2. Only VM units open the KVM devices"
kvmgid=$(getent group kvm | cut -d: -f3)
[ -n "$kvmgid" ] || die "no kvm group"
members=$(getent group kvm | cut -d: -f4)
[ -z "$members" ] && pass "kvm has no members" || fail "kvm members: $members"
prim=$(getent passwd | awk -F: -v g="$kvmgid" '$4 == g {print $1}')
[ -z "$prim" ] && pass "no account has kvm as primary group" || fail "kvm is the primary group of: $prim"
for dev in /dev/kvm /dev/vhost-net /dev/vhost-vsock; do
  [ -c "$dev" ] || { error "$dev missing"; continue; }
  m=$(stat -c '%a %U:%G' "$dev")
  [ "$m" = "660 root:kvm" ] && pass "$dev 0660 root:kvm" || fail "$dev is $m"
  if acl=$(getfacl -cp "$dev" 2>&1); then
    extra=$(grep -E '^(user|group):[^:]+:' <<<"$acl" || true)
    [ -z "$extra" ] && pass "$dev no named ACL entries" || fail "$dev ACL: $extra"
  else error "getfacl $dev: $acl"; fi
  for u in bree nobody microvm "vm-$SANDBOXED"; do
    expect_denied "$u cannot open $dev outside a VM unit" "$u" "" bash -c 'exec 3<>"$1"' _ "$dev"
  done
done

echo "== 3. $SANDBOXED's VMM cannot reach other guests' disks or credentials"
n=0
for f in /services/*.img /microvms/*/*.img /blockchain/*.img "$KEYS"/*.img; do
  [ -e "$f" ] || continue
  case $f in "$KEYS/$SANDBOXED.img"|"/services/$SANDBOXED.img"|/microvms/"$SANDBOXED"/*) continue;; esac
  expect_denied "vm-$SANDBOXED cannot read $f" "vm-$SANDBOXED" "" head -c1 -- "$f"; n=$((n + 1))
done
[ "$n" -gt 0 ] || error "found no other guests' images to test"
# Outside its unit, not even its own key: the key directory is root:microvm.
expect_denied "vm-$SANDBOXED cannot read its own key outside its unit" "vm-$SANDBOXED" "" head -c1 -- "$KEYS/$SANDBOXED.img"
# Inside its unit's mount namespace, as its user: its own key, nothing else.
# Only /nix/store exists in there: tools by their store paths.
HEAD=$(realpath -- "$(command -v head)"); LS=$(realpath -- "$(command -v ls)")
inside() { nsenter -t "$pid" -m -S "$(id -u "vm-$SANDBOXED")" -G "$(id -g "vm-$SANDBOXED")" -- "$@"; }
if inside "$HEAD" -c1 -- "$KEYS/$SANDBOXED.img" >/dev/null 2>&1; then
  pass "inside its unit, $SANDBOXED reads its own key (control)"
else error "inside its unit, $SANDBOXED cannot read its own key"; fi
keys=$(inside "$LS" -A -- "$KEYS" 2>&1) || true
[ "$keys" = "$SANDBOXED.img" ] && pass "inside its unit, only its own key exists" || fail "inside its unit, keys: $keys"
for p in /microvms /services /blockchain /home /root /etc/nixos /persist/etc/ssh "$STATE/$LEGACY"; do
  if [ -e "$root$p" ]; then fail "$SANDBOXED's VMM sees $p"; else pass "$SANDBOXED's VMM does not see $p"; fi
done
extra=$(find "$root/var/lib" -mindepth 1 -maxdepth 2 ! -path "$root$STATE" ! -path "$root$STATE/$SANDBOXED" -printf '/var/lib/%P ' 2>/dev/null)
[ -z "$extra" ] && pass "$SANDBOXED's VMM sees only its own state directory under /var/lib" || fail "$SANDBOXED's VMM sees: $extra"

echo "== 4. VMM identities cannot change root's runner pointers"
# Real state, read only.
for v in "$SANDBOXED" "$LEGACY"; do
  m=$(stat -c '%U %a' "$STATE/$v")
  [ "$m" = "root 1770" ] && pass "$v directory root's, sticky 1770" || fail "$v directory is $m"
  for p in current booted flake; do
    if [ ! -e "$STATE/$v/$p" ] && [ ! -L "$STATE/$v/$p" ]; then
      [ "$p" = current ] && fail "$v/current missing" || skip "$v/$p absent"; continue
    fi
    o=$(stat -c %U "$STATE/$v/$p")
    [ "$o" = root ] && pass "$v/$p root's" || fail "$v/$p is $o's"
  done
done
# The mechanism, on a copy with the same ownership and mode.
m=$(scratchdir); chmod 0755 "$m" || die "chmod scratch"
install -d -m 1770 -o root -g "vm-$SANDBOXED" "$m/vm" && ln -s /nix/store "$m/vm/current" || die "pointer fixture failed"
expect_granted "vm-$SANDBOXED creates its own files there (control)" "vm-$SANDBOXED" touch -- "$m/vm/socket"
expect_denied "vm-$SANDBOXED cannot replace a root pointer" "vm-$SANDBOXED" "" ln -sfn -- /tmp "$m/vm/current"
expect_denied "vm-$SANDBOXED cannot remove a root pointer" "vm-$SANDBOXED" "" rm -f -- "$m/vm/current"
expect_denied "vm-$SANDBOXED cannot rename a root pointer" "vm-$SANDBOXED" "" mv -f -- "$m/vm/current" "$m/vm/x"
[ "$(readlink -- "$m/vm/current")" = /nix/store ] && pass "pointer unchanged" || fail "pointer changed"

echo "== 5. The check rejects invalid runner pointers"
# The installed check script, on a scratch state directory under the real VM
# name, so every check is exercised on its own (not just the name check).
script=$(systemctl show "microvm-verify@$SANDBOXED" -p ExecStart --value | grep -oE '/nix/store/[^ ;]+-start' | head -1)
[ -x "$script" ] || die "cannot find the installed check script"
nonrunner=$(realpath -- "$(command -v bash)" | cut -d/ -f1-4)
[[ "$nonrunner" =~ $STORE_RE ]] || die "bad non-runner fixture: $nonrunner"
s=$(scratchdir)
sed "s|/var/lib/microvms|$s|g" "$script" > "$s/verify" || die "copy check script"
grep -q -- "$s" "$s/verify" || die "check script has no state directory to redirect"
fx_current()   { ln -s -- "$1" current; }
fx_both()      { ln -s -- "$1" current && ln -s -- "$2" booted; }
fx_indirect()  { ln -s -- "$1" hop && ln -s -- "$PWD/hop" current; }
fx_ptr_owner() { ln -s -- "$1" current && chown -h -- "$2" current; }
fx_dir_owner() { ln -s -- "$1" current && chown -- "$2" .; }
fx_none()      { :; }
case_() { # expect (pass|reject), description, fixture function, args...
  local want=$1 what=$2; shift 2; local d=$s/$SANDBOXED got
  rm -rf -- "$d"
  install -d -m 1770 -o root -g "vm-$SANDBOXED" "$d" || { error "$what: setup"; return; }
  ( cd -- "$d" && "$@" ) || { error "$what: fixture failed"; return; }
  if bash "$s/verify" "$SANDBOXED" >/dev/null 2>&1; then got=pass; else got=reject; fi
  [ "$got" = "$want" ] && pass "$want: $what" || fail "expected $want, got $got: $what"
}
case_ pass   "$SANDBOXED's own runner (control)"  fx_current "$real"
case_ pass   "own runner as current and booted (control)" fx_both "$real" "$real"
case_ reject "pointer to /tmp"                    fx_current /tmp
case_ reject "another VM's runner"                fx_current "$other"
case_ reject "store path that is no runner"       fx_current "$nonrunner"
case_ reject "indirect link"                      fx_indirect "$real"
case_ reject "pointer not root's"                 fx_ptr_owner "$real" "vm-$SANDBOXED"
case_ reject "VM directory not root's"            fx_dir_owner "$real" "vm-$SANDBOXED"
case_ reject "valid current, invalid booted"      fx_both "$real" /tmp
case_ reject "dangling pointer"                   fx_current "/nix/store/00000000000000000000000000000000-microvm-firecracker-$SANDBOXED"
case_ reject "no current at all"                  fx_none
systemctl start "microvm-verify@$SANDBOXED" && pass "the real unit accepts $SANDBOXED (control)" || fail "the real unit rejects $SANDBOXED"

echo "== 5b. A failed check stops what depends on it"
t=zz-acceptance-$$-$RANDOM; d=$STATE/$t
[ ! -e "$d" ] || die "$d already exists"
scratch+=("$d"); failed_units+=("microvm-verify@$t.service")
install -d -m 1770 -o root -g microvm "$d" && ln -s /tmp "$d/current" || die "propagation fixture failed"
mk=$(scratchdir)/marker
dep() { # verify instance: does a unit requiring it run?
  rm -f -- "$mk"
  systemd-run --quiet --wait --collect --unit="zz-acceptance-dep-$$-$RANDOM" \
    -p Requires="microvm-verify@$1.service" -p After="microvm-verify@$1.service" \
    touch -- "$mk" >/dev/null 2>&1
  [ -e "$mk" ]
}
since=$(date +%s)
if dep "$t"; then fail "a dependent ran despite a failed check"; else
  if journalctl -u "microvm-verify@$t" --since "@$since" -o cat 2>/dev/null | grep -q "is not $t's MicroVM runner"; then
    pass "a dependent did not run; the check failed for the expected reason"
  else error "a dependent did not run, but the check's failure reason was not found"; fi
fi
dep "$SANDBOXED" && pass "a dependent ran after a passed check (control)" || fail "a dependent did not run after a passed check"
for u in microvm@ microvm-tap-interfaces@ microvm-set-booted@ microvm-macvtap-interfaces@ microvm-pci-devices@ microvm-virtiofsd@; do
  r=$(systemctl show "${u}$SANDBOXED" -p Requires --value); a=$(systemctl show "${u}$SANDBOXED" -p After --value)
  if [[ " $r " == *" microvm-verify@$SANDBOXED.service "* ]] && [[ " $a " == *" microvm-verify@$SANDBOXED.service "* ]]; then
    pass "${u} requires and follows the check"
  else fail "${u}: Requires/After lack the check"; fi
done
r=$(systemctl show "microvm@$SANDBOXED" -p Requires --value); a=$(systemctl show "microvm@$SANDBOXED" -p After --value)
[[ " $r " == *" microvm-sandbox-own@$SANDBOXED.service "* ]] && [[ " $a " == *" microvm-sandbox-own@$SANDBOXED.service "* ]] \
  && pass "microvm@$SANDBOXED requires and follows the handover" || fail "microvm@$SANDBOXED: Requires/After lack the handover"

echo "== 5c. The sandbox on the running VMM"
bad=0 minf=""
for st in /proc/"$pid"/task/*/status; do
  [ "$(awk '/^Seccomp:/{print $2}' "$st")" = 2 ] || bad=$((bad + 1))
  f=$(awk '/^Seccomp_filters:/{print $2}' "$st"); [ -z "$minf" ] || [ "$f" -lt "$minf" ] && minf=$f
done
[ "$bad" = 0 ] && pass "seccomp filtering on every thread (at least $minf filters each)" || fail "$bad threads without seccomp filtering"
find "/proc/$pid/fd" -lname /dev/kvm 2>/dev/null | grep -q . \
  && pass "the VMM holds /dev/kvm (control: authorized access works)" || fail "the VMM has no /dev/kvm open"
devs=$(find "$root/dev" \( -type c -o -type b \) -printf '%P\n' 2>/dev/null | sort | tr '\n' ' ')
allowed=" full kvm net/tun null ptmx pts/ptmx random tty urandom zero "
unexpected=""; for x in $devs; do [[ "$allowed" == *" $x "* ]] || unexpected+="$x "; done
[ -n "$devs" ] || error "could not list the VMM's /dev"
[ -z "$unexpected" ] && pass "the VMM's /dev holds only allowed devices (recursive)" || fail "unexpected devices: $unexpected"
prop() { systemctl show "microvm@$SANDBOXED" -p "$1" --value; }
[ "$(prop RestrictAddressFamilies)" = AF_UNIX ] && pass "CONFIG: sockets limited to AF_UNIX" || fail "CONFIG: address families: $(prop RestrictAddressFamilies)"
deny=" $(prop IPAddressDeny) "
[[ "$deny" == *" 0.0.0.0/0 "* ]] && [[ "$deny" == *" ::/0 "* ]] && [ -z "$(prop IPAddressAllow)" ] \
  && pass "CONFIG: all IPv4 and IPv6 traffic denied, nothing allowed" || fail "CONFIG: IPAddressDeny=$(prop IPAddressDeny) IPAddressAllow=$(prop IPAddressAllow)"
[ "$(prop DevicePolicy)" = closed ] && pass "CONFIG: DevicePolicy closed" || fail "CONFIG: DevicePolicy $(prop DevicePolicy)"
da=$(prop DeviceAllow | tr ',' '\n' | sed 's/^ *//' | sort | tr '\n' ';')
[ "$da" = "/dev/kvm rw;/dev/net/tun rw;" ] && pass "CONFIG: DeviceAllow exactly /dev/kvm, /dev/net/tun" || fail "CONFIG: DeviceAllow $da"

echo "== 6. Nix daemon access"
# A writable HOME, so a refusal can only come from the daemon; a denial
# counts only if the daemon itself logged refusing that user.
nh=$(scratchdir); chmod 1777 "$nh" || die "chmod nix home"
NIX=$(realpath -- "$(command -v nix)")
nixtry() { # user
  runuser -u "$1" -- env HOME="$nh" XDG_CACHE_HOME="$nh" \
    "$NIX" --extra-experimental-features nix-command store info --store daemon >/dev/null 2>&1
}
if nixtry wheatley-deploy; then pass "wheatley-deploy can use the nix-daemon"
else fail "wheatley-deploy cannot use the nix-daemon (tonight's VPS deploys would fail)"; fi
for u in microvm "vm-$SANDBOXED" nobody; do
  since=$(date +%s)
  if nixtry "$u"; then fail "$u can use the nix-daemon"
  elif journalctl -u nix-daemon --since "@$since" -o cat 2>/dev/null | grep -q "'$u' is not allowed to connect"; then
    pass "$u cannot use the nix-daemon (refused by the daemon)"
  else error "$u: nix failed, but the daemon logged no refusal"; fi
done

echo "== 7. systemd's exposure score for $SANDBOXED"
systemd-analyze security "microvm@$SANDBOXED" --no-pager 2>/dev/null | tail -1

# The VMMs must not have restarted during the tests.
[ "$(systemctl show "microvm@$SANDBOXED" -p MainPID --value)" = "$pid" ] \
  && [ "$(systemctl show "microvm@$LEGACY" -p MainPID --value)" = "$lpid" ] \
  && pass "no VMM restarted during the tests" || fail "a VMM restarted during the tests"

echo
echo "$passes passed, $fails failed, $errors inconclusive, $skips skipped (optional items)"
if [ "$fails" = 0 ] && [ "$errors" = 0 ]; then echo "ALL PASSED"; exit 0; fi
echo "NOT PASSED"; exit 1
