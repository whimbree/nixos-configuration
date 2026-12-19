#!/usr/bin/env bash
# Acceptance tests for the MicroVM confinement on bastion
# (bastion/microvm-confine.nix, bastion/microvm-sandbox.nix): mostly negative
# tests, i.e. what must NOT be possible. Run as root after each rebuild that
# touches microvm.nix, systemd or the kernel, and after a reboot:
#
#   sudo bash scripts/vmm-acceptance.sh            # no VM restarts
#   sudo bash scripts/vmm-acceptance.sh --restart  # first restart the test VMs
#   sudo SANDBOXED=navidrome OTHER=blog bash scripts/vmm-acceptance.sh  # other VMs
#
# SANDBOXED is the VM under test; OTHER, a second VM, is what it must not
# reach. Restarting jellyfin interrupts its users: --restart refuses it unless
# RESTART_JELLYFIN=yes.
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
# Never end a pipeline in "grep -q": it exits at the first match, the writer
# then dies of SIGPIPE, and pipefail turns the match into a failure. Plain
# grep (to /dev/null) reads to the end.

SANDBOXED=${SANDBOXED:-blog}  # the VM under test
OTHER=${OTHER:-navidrome}      # another VM, the cross-VM target
[ "$SANDBOXED" != "$OTHER" ] || { echo "ABORT: SANDBOXED and OTHER must differ"; exit 2; }
STATE=/var/lib/microvms
KEYS=/persist/etc/sops/vm-keys
STORE_RE='^/nix/store/[0-9a-z]{32}-[^/]+$'

fails=0 passes=0 errors=0 skips=0
restart_result="" restart_ok="" clean=()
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
scratchdir() { # variable name: a new private scratch directory, registered
  # for cleanup (no command substitution: that would lose the registration)
  local d; d=$(mktemp -d /tmp/zz-acceptance.XXXXXX) || die "mktemp failed"
  scratch+=("$d"); printf -v "$1" '%s' "$d"
}
export LC_ALL=C   # stable error messages to classify
m="" s="" mkd=""   # set by scratchdir (printf -v)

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
command -v fuser >/dev/null || die "missing tool: fuser"
# Each identity must be able to run something harmless, or a refusal by
# runuser itself would look like a denied access.
for u in bree nobody microvm "vm-$SANDBOXED" "vm-$OTHER" wheatley-deploy; do
  runuser -u "$u" -- true || die "cannot run commands as $u"
done

if [ "${1:-}" = --restart ]; then
  for v in "$SANDBOXED" "$OTHER"; do
    [ "$v" != jellyfin ] || [ "${RESTART_JELLYFIN:-}" = yes ] \
      || die "--restart would restart jellyfin (users!): set RESTART_JELLYFIN=yes, or pick other VMs"
  done
  echo "== restarting $SANDBOXED and $OTHER"
  t0=$(date +%s)
  systemctl restart "microvm@$SANDBOXED" "microvm@$OTHER" || die "restart failed"
  took=$(( $(date +%s) - t0 ))
  # A stop must end without systemd's timeout and SIGKILL (a VMM that is PID 1
  # of its namespace ignores SIGTERM).
  killed=$(journalctl -u "microvm@$SANDBOXED" -u "microvm@$OTHER" --since "@$t0" -o cat 2>/dev/null \
    | grep -E "stop-sigterm' timed out|with signal SIGKILL" || true)
  restart_result="restart took ${took}s"
  [ -z "$killed" ] && restart_ok=1 || restart_ok=""
  # And the guests must have shut down, not been cut off: Firecracker's
  # Ctrl-Alt-Del makes them reboot (reboot=k), which ends the VMM.
  # The kernel's last line ("reboot: Restarting system") does not always
  # reach the log before the VMM exits; systemd's reboot target does.
  # The console lines reach the journal with a delay: look for up to 15 s.
  clean=()
  for v in "$SANDBOXED" "$OTHER"; do
    r=no
    for _ in $(seq 15); do
      if journalctl -u "microvm@$v" --since "@$t0" -o cat 2>/dev/null \
           | grep -E "Reached target System (Reboot|Power.Off)|reboot: (Restarting system|Power down)" >/dev/null; then r=yes; break; fi
      sleep 1
    done
    clean+=("$v:$r")
  done
  for _ in $(seq 60); do
    [ "$(systemctl is-active "microvm@$SANDBOXED")" = active ] \
      && [ "$(systemctl is-active "microvm@$OTHER")" = active ] && break
    sleep 1
  done
fi
for v in "$SANDBOXED" "$OTHER"; do
  [ "$(systemctl is-active "microvm@$v")" = active ] || die "microvm@$v is not active"
done
pid=$(systemctl show "microvm@$SANDBOXED" -p MainPID --value)
opid=$(systemctl show "microvm@$OTHER" -p MainPID --value)
[ "${pid:-0}" -gt 0 ] && [ "${opid:-0}" -gt 0 ] || die "no main process"
inv=$(systemctl show "microvm@$SANDBOXED" -p InvocationID --value)
oinv=$(systemctl show "microvm@$OTHER" -p InvocationID --value)
root=/proc/$pid/root

# Real pointer targets, used below as fixtures: must look like store paths
# before they are used at all.
real=$(readlink -- "$STATE/$SANDBOXED/current") || die "cannot read $SANDBOXED/current"
other=$(readlink -- "$STATE/$OTHER/current") || die "cannot read $OTHER/current"
[[ "$real" =~ $STORE_RE ]] || die "$SANDBOXED/current is not a store path: $real"
[[ "$other" =~ $STORE_RE ]] || die "$OTHER/current is not a store path: $other"

echo "== 1. VMs run with their intended identities"
pass "$SANDBOXED and $OTHER active"
if [ -n "${restart_result:-}" ]; then
  [ -n "$restart_ok" ] && pass "both stopped without timeout or SIGKILL ($restart_result)" \
    || fail "a stop timed out or needed SIGKILL ($restart_result)"
  for c in "${clean[@]}"; do
    [ "${c#*:}" = yes ] && pass "${c%%:*}: guest shut down cleanly on stop" \
      || fail "${c%%:*}: guest did not shut down on stop (power cut)"
  done
fi
kvm=$(getent group kvm | cut -d: -f3)
field() { awk -v k="$2:" '$1 == k {$1=""; sub(/^ /, ""); print}' "/proc/$1/status"; }
check_ids() { # pid, vm, user, primary group: real, effective, saved and
  # filesystem IDs all that user/group; supplementary groups kvm alone.
  local u g
  u=$(id -u "$3"); g=$(getent group "$4" | cut -d: -f3)
  [ "$(field "$1" Uid)" = "$u $u $u $u" ] && pass "$2: all UIDs $3" || fail "$2: UIDs $(field "$1" Uid), not $3"
  [ "$(field "$1" Gid)" = "$g $g $g $g" ] && pass "$2: all GIDs $4" || fail "$2: GIDs $(field "$1" Gid), not $4"
  # kvm required; the primary group may be listed again; nothing else.
  local x extra="" have=""
  for x in $(field "$1" Groups); do
    if [ "$x" = "$kvm" ]; then have=1; elif [ "$x" != "$g" ]; then extra+="$x "; fi
  done
  [ -n "$have" ] && [ -z "$extra" ] && pass "$2: supplementary groups kvm (and its own) only" \
    || fail "$2: supplementary groups $(field "$1" Groups)"
  local c; for c in CapInh CapPrm CapEff CapAmb; do
    [ "$(field "$1" "$c")" = 0000000000000000 ] || { fail "$2: $c $(field "$1" "$c")"; return; }
  done
  pass "$2: no inheritable, permitted, effective or ambient capabilities"
}
check_ids "$pid" "$SANDBOXED" "vm-$SANDBOXED" "vm-$SANDBOXED"
check_ids "$opid" "$OTHER" "vm-$OTHER" "vm-$OTHER"
# No VMM on the shared microvm user.
onshared=""
for u in $(systemctl list-units --plain --no-legend --state=active "microvm@*.service" | awk "{print \$1}"); do
  p=$(systemctl show "$u" -p MainPID --value)
  [ "${p:-0}" -gt 0 ] || continue
  [ "$(stat -c %U "/proc/$p")" = microvm ] && onshared+="$u "
done
[ -z "$onshared" ] && pass "no VMM runs as the shared microvm user" || fail "VMMs running as microvm: $onshared"
[ "$(field "$pid" CapBnd)" = 0000000000000000 ] && pass "$SANDBOXED: empty capability bounding set" || fail "$SANDBOXED: CapBnd $(field "$pid" CapBnd)"
[ "$(field "$pid" NoNewPrivs)" = 1 ] && pass "$SANDBOXED: no new privileges" || fail "$SANDBOXED: NoNewPrivs off"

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
# Every process holding a KVM device belongs to a VM unit.
for dev in /dev/kvm /dev/vhost-net /dev/vhost-vsock; do
  holders=$(fuser "$dev" 2>/dev/null | xargs) || true
  [ -n "$holders" ] || { [ "$dev" = /dev/kvm ] && error "no process holds /dev/kvm (the VMs should)" || skip "no process holds $dev"; continue; }
  stray=""
  for h in $holders; do
    grep -qE '/system-microvm\.slice/microvm@[^/]+\.service$' "/proc/$h/cgroup" 2>/dev/null || stray+="$h($(cat "/proc/$h/comm" 2>/dev/null)) "
  done
  [ -z "$stray" ] && pass "$dev held only by VM units ($(wc -w <<<"$holders") processes)" || fail "$dev held outside VM units: $stray"
done

echo "== 2b. Passthrough device nodes are their VM's VMM's alone"
# The VFIO group nodes, the VFIO cdevs and iommufd (bastion/vfio.nix,
# microvm-sandbox.nix): each a vm-<name> group's, 0660, and closed to
# everyone else.
nodes=(); for n in /dev/vfio/[0-9]* /dev/vfio/devices/vfio* /dev/iommu; do [ -c "$n" ] && nodes+=("$n"); done
if [ "${#nodes[@]}" = 0 ]; then skip "no VFIO or iommufd nodes (no passthrough)"; else
  for n in "${nodes[@]}"; do
    m=$(stat -c '%a %U:%G' "$n")
    [[ "$m" =~ ^660\ root:vm-[a-z0-9-]+$ ]] && pass "$n $m" || fail "$n is $m"
    for u in bree nobody microvm; do
      expect_denied "$u cannot open $n" "$u" "" bash -c 'exec 3<>"$1"' _ "$n"
    done
    g=$(stat -c %G "$n")
    if [ "$g" != "vm-$SANDBOXED" ]; then
      expect_denied "vm-$SANDBOXED cannot open $n ($g's)" "vm-$SANDBOXED" "" bash -c 'exec 3<>"$1"' _ "$n"
    fi
  done
fi

echo "== 3. $SANDBOXED's VMM cannot reach other guests' disks or credentials"
# Disks of its own outside /microvms/<vm> and /services/<vm>.img
# (bastion/microvm-sandbox.nix extraImages).
own_extra=""
case $SANDBOXED in jellyfin) own_extra=/services/jellyfin-config.img;; airvpn-switzerland) own_extra=/blockchain/monerod.img;; esac
n=0
for f in /services/*.img /microvms/*/*.img /blockchain/*.img "$KEYS"/*.img; do
  [ -e "$f" ] || continue
  case $f in "$KEYS/$SANDBOXED.img"|"/services/$SANDBOXED.img"|/microvms/"$SANDBOXED"/*) continue;; esac
  [ -n "$own_extra" ] && [ "$f" = "$own_extra" ] && continue
  expect_denied "vm-$SANDBOXED cannot read $f" "vm-$SANDBOXED" "" head -c1 -- "$f"; n=$((n + 1))
done
[ "$n" -gt 0 ] || error "found no other guests' images to test"
# Its sops key image, if it has one (not every VM does).
haskey=""; [ -f "$KEYS/$SANDBOXED.img" ] && haskey=1
# Outside its unit, not even its own key: the key directory is root:microvm.
if [ -n "$haskey" ]; then
  expect_denied "vm-$SANDBOXED cannot read its own key outside its unit" "vm-$SANDBOXED" "" head -c1 -- "$KEYS/$SANDBOXED.img"
else skip "$SANDBOXED has no sops key image"; fi
# Inside its unit's mount namespace and root, as its user. This tests what
# it can see and its file permissions, not its seccomp filters, capabilities
# or device policy (those: 5c). Only /nix/store exists in there: tools by
# their store paths.
# The store path of each tool's own link, not fully resolved: coreutils
# is one multi-call binary that needs the name it is called by.
storetool() { printf '%s/%s' "$(dirname -- "$(realpath -- "$(command -v "$1")")")" "$1"; }
HEAD=$(storetool head); LS=$(storetool ls); CAT=$(storetool cat)
for x in "$HEAD" "$LS" "$CAT"; do [[ "$x" == /nix/store/* ]] && [ -x "$x" ] || die "no store path for $x"; done
inside() {
  nsenter --target "$pid" --mount --pid --root --wdns=/ \
    --setuid "$(id -u "vm-$SANDBOXED")" --setgid "$(id -g "vm-$SANDBOXED")" -- "$@"
}
raw=$(inside "$CAT" /proc/self/status 2>&1)
ig=$(awk '$1 == "Uid:" {u=$2} $1 == "Groups:" {$1=""; g=$0} END {print u "|" g}' <<<"$raw")
if [ "${ig%%|*}" != "$(id -u "vm-$SANDBOXED")" ] || [ -n "${ig#*|}" ]; then
  die "nsenter did not give the expected identity (uid|groups): $ig; output: ${raw:0:300}"
fi
if [ -n "$haskey" ]; then
  if inside "$HEAD" -c1 -- "$KEYS/$SANDBOXED.img" >/dev/null 2>&1; then
    pass "MOUNT NS: $SANDBOXED reads its own key (control)"
  else error "MOUNT NS: $SANDBOXED cannot read its own key"; fi
  keys=$(inside "$LS" -A -- "$KEYS" 2>&1) || true
  [ "$keys" = "$SANDBOXED.img" ] && pass "MOUNT NS: only its own key exists" || fail "MOUNT NS: keys: $keys"
else
  keys=$(inside "$LS" -A -- "$KEYS" 2>/dev/null) || true
  [ -z "$keys" ] && pass "MOUNT NS: no key images visible (it has none)" || fail "MOUNT NS: keys: $keys"
fi
# Disk directories: present only for its own disks, and holding only those.
extra=""
case $SANDBOXED in jellyfin) extra=jellyfin-config.img;; airvpn-switzerland) extra=monerod.img;; esac
for p in /microvms /services /blockchain; do
  if [ ! -e "$root$p" ]; then pass "$SANDBOXED's VMM does not see $p"; continue; fi
  if ! entries=$(ls -A -- "$root$p" 2>&1); then error "cannot list the VMM's $p: $entries"; continue; fi
  bad=""
  for e in $entries; do
    if [ "$e" != "$SANDBOXED" ] && [ "$e" != "$SANDBOXED.img" ] && [ "$e" != "$extra" ]; then bad+="$e "; fi
  done
  [ -z "$bad" ] && pass "$SANDBOXED's VMM sees in $p only its own: $(xargs <<<"$entries")" || fail "$SANDBOXED's VMM sees in $p: $bad"
done
for p in /home /root /etc/nixos /persist/etc/ssh "$STATE/$OTHER"; do
  if [ -e "$root$p" ]; then fail "$SANDBOXED's VMM sees $p"; else pass "$SANDBOXED's VMM does not see $p"; fi
done
if extra=$(find "$root/var/lib" -mindepth 1 -maxdepth 2 ! -path "$root$STATE" ! -path "$root$STATE/$SANDBOXED" -printf '/var/lib/%P '); then :; else error "cannot list the VMM's /var/lib"; fi
[ -z "$extra" ] && pass "$SANDBOXED's VMM sees only its own state directory under /var/lib" || fail "$SANDBOXED's VMM sees: $extra"

echo "== 4. VMM identities cannot change root's runner pointers"
# Real state, read only.
for v in "$SANDBOXED" "$OTHER"; do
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
scratchdir m; chmod 0755 "$m" || die "chmod scratch"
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
scratchdir s
sed "s|/var/lib/microvms|$s|g" "$script" > "$s/verify" || die "copy check script"
grep -q -- "$s" "$s/verify" || die "check script has no state directory to redirect"
fx_current()   { ln -s -- "$1" current; }
fx_both()      { ln -s -- "$1" current && ln -s -- "$2" booted; }
fx_indirect()  { ln -s -- "$1" hop && ln -s -- "$PWD/hop" current; }
fx_ptr_owner() { ln -s -- "$1" current && chown -h -- "$2" current; }
fx_dir_owner() { ln -s -- "$1" current && chown -- "$2" .; }
fx_none()      { :; }
case_() { # expect (pass|reject), description, expected reason, fixture, args...
  # A rejection counts only for the expected reason: a broken check script
  # also exits non-zero.
  local want=$1 what=$2 why=$3; shift 3; local d=$s/$SANDBOXED out rc
  rm -rf -- "$d"
  install -d -m 1770 -o root -g "vm-$SANDBOXED" "$d" || { error "$what: setup"; return; }
  ( cd -- "$d" && "$@" ) || { error "$what: fixture failed"; return; }
  out=$(bash "$s/verify" "$SANDBOXED" 2>&1); rc=$?
  if [ "$want" = pass ]; then
    [ "$rc" = 0 ] && pass "pass: $what" || fail "rejected: $what: ${out:0:160}"
  elif [ "$rc" = 0 ]; then fail "accepted: $what"
  elif [[ "$out" == *"$why"* ]]; then pass "reject: $what ($why)"
  else error "rejected for another reason: $what: ${out:0:160}"; fi
}
case_ pass   "$SANDBOXED's own runner (control)" "" fx_current "$real"
case_ pass   "own runner as current and booted (control)" "" fx_both "$real" "$real"
case_ reject "pointer to /tmp" "current -> /tmp is not $SANDBOXED's MicroVM runner" fx_current /tmp
case_ reject "another VM's runner" "current -> $other is not $SANDBOXED's MicroVM runner" fx_current "$other"
case_ reject "store path that is no runner" "current -> $nonrunner is not $SANDBOXED's MicroVM runner" fx_current "$nonrunner"
case_ reject "indirect link" "is not a direct store link" fx_indirect "$real"
case_ reject "pointer not root's" "current is not root's" fx_ptr_owner "$real" "vm-$SANDBOXED"
case_ reject "VM directory not root's" "VM directory is not root's" fx_dir_owner "$real" "vm-$SANDBOXED"
case_ reject "valid current, invalid booted" "booted -> /tmp is not $SANDBOXED's MicroVM runner" fx_both "$real" /tmp
case_ reject "dangling pointer" "current dangles" fx_current "/nix/store/00000000000000000000000000000000-microvm-firecracker-$SANDBOXED"
case_ reject "no current at all" "current is not a symlink" fx_none
systemctl start "microvm-verify@$SANDBOXED" && pass "the real unit accepts $SANDBOXED (control)" || fail "the real unit rejects $SANDBOXED"

echo "== 5b. A failed check stops what depends on it"
t=zz-acceptance-$$-$RANDOM; d=$STATE/$t
[ ! -e "$d" ] || die "$d already exists"
scratch+=("$d"); failed_units+=("microvm-verify@$t.service")
install -d -m 1770 -o root -g microvm "$d" && ln -s /tmp "$d/current" || die "propagation fixture failed"
scratchdir mkd; mk=$mkd/marker
dep() { # verify instance: does a unit requiring it run?
  rm -f -- "$mk"
  systemd-run --quiet --wait --collect --unit="zz-acceptance-dep-$$-$RANDOM" \
    -p Requires="microvm-verify@$1.service" -p After="microvm-verify@$1.service" \
    touch -- "$mk" >/dev/null 2>&1
  [ -e "$mk" ]
}
since=$(date +%s)
if dep "$t"; then fail "a dependent ran despite a failed check"; else
  if journalctl -u "microvm-verify@$t" --since "@$since" -o cat 2>/dev/null | grep "is not $t's MicroVM runner" >/dev/null; then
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
find "/proc/$pid/fd" -lname /dev/kvm 2>/dev/null | grep . >/dev/null \
  && pass "the VMM holds /dev/kvm (control: authorized access works)" || fail "the VMM has no /dev/kvm open"
devs=$(find "$root/dev" \( -type c -o -type b \) -printf '%P\n') || error "find failed on the VMM's /dev"
devs=$(sort <<<"$devs" | tr '\n' ' ')
prop() { systemctl show "microvm@$SANDBOXED" -p "$1" --value; }
# A VM with PCI passthrough also has the VFIO and iommufd nodes.
pci=""; [[ " $(prop BindPaths) " =~ [[:space:]]-?/dev/vfio[:[:space:]] ]] && pci=1
allowed=" full kvm net/tun null ptmx random tty urandom zero "
unexpected=""
for x in $devs; do
  [[ "$allowed" == *" $x "* ]] && continue
  [ -n "$pci" ] && [[ "$x" == iommu || "$x" == vfio/* ]] && continue
  unexpected+="$x "
done
[ -n "$devs" ] || error "could not list the VMM's /dev"
[ -z "$unexpected" ] && pass "the VMM's /dev holds only allowed devices (recursive)" || fail "unexpected devices: $unexpected"
[ "$(prop RestrictAddressFamilies)" = AF_UNIX ] && pass "CONFIG: sockets limited to AF_UNIX" || fail "CONFIG: address families: $(prop RestrictAddressFamilies)"
deny=" $(prop IPAddressDeny) "
[[ "$deny" == *" 0.0.0.0/0 "* ]] && [[ "$deny" == *" ::/0 "* ]] && [ -z "$(prop IPAddressAllow)" ] \
  && pass "CONFIG: all IPv4 and IPv6 traffic denied, nothing allowed" || fail "CONFIG: IPAddressDeny=$(prop IPAddressDeny) IPAddressAllow=$(prop IPAddressAllow)"
[ "$(prop DevicePolicy)" = closed ] && pass "CONFIG: DevicePolicy closed" || fail "CONFIG: DevicePolicy $(prop DevicePolicy)"
# One entry per line; char-rtc r is systemd's own, from ProtectClock.
da=$(prop DeviceAllow | sort | tr '\n' ';')
want="/dev/kvm rw;/dev/net/tun rw;char-rtc r;"
[ -n "$pci" ] && want="/dev/iommu rw;/dev/kvm rw;/dev/net/tun rw;char-rtc r;char-vfio-dev rw;"
[ "$da" = "$want" ] && pass "CONFIG: DeviceAllow exactly $want (char-rtc r: ProtectClock)" || fail "CONFIG: DeviceAllow $da, not $want"

echo "== 6. Nix daemon access"
# A private writable HOME per user, so a refusal can only come from the daemon; a denial
# counts only if the daemon itself logged refusing that user.
NIX=$(realpath -- "$(command -v nix)")
nixtry() { # user; with its own private HOME
  # Lix: "store ping" (no "store info"). The daemon runs as one unit per
  # connection (nix-daemon@...), hence the pattern below.
  local nh; scratchdir nh; chown -- "$1" "$nh" && chmod 0700 "$nh" || die "nix home for $1"
  runuser -u "$1" -- env HOME="$nh" XDG_CACHE_HOME="$nh" \
    "$NIX" --extra-experimental-features nix-command store ping --store daemon >/dev/null 2>&1
}
if nixtry wheatley-deploy; then pass "wheatley-deploy can use the nix-daemon"
else fail "wheatley-deploy cannot use the nix-daemon (tonight's VPS deploys would fail)"; fi
for u in microvm "vm-$SANDBOXED" nobody; do
  since=$(date +%s)
  if nixtry "$u"; then fail "$u can use the nix-daemon"
  elif journalctl -u 'nix-daemon*' --since "@$since" -o cat 2>/dev/null | grep "'$u' is not allowed to connect" >/dev/null; then
    pass "$u cannot use the nix-daemon (refused by the daemon)"
  else error "$u: nix failed, but the daemon logged no refusal"; fi
done

echo "== 7. systemd's exposure score for $SANDBOXED"
systemd-analyze security "microvm@$SANDBOXED" --no-pager 2>/dev/null | tail -1

# The VMMs must not have restarted during the tests.
[ "$(systemctl show "microvm@$SANDBOXED" -p MainPID --value)" = "$pid" ] \
  && [ "$(systemctl show "microvm@$OTHER" -p MainPID --value)" = "$opid" ] \
  && [ "$(systemctl show "microvm@$SANDBOXED" -p InvocationID --value)" = "$inv" ] \
  && [ "$(systemctl show "microvm@$OTHER" -p InvocationID --value)" = "$oinv" ] \
  && pass "no VMM restarted during the tests" || fail "a VMM restarted during the tests"

echo
echo "$passes passed, $fails failed, $errors inconclusive, $skips skipped (optional items)"
if [ "$fails" = 0 ] && [ "$errors" = 0 ]; then echo "ALL PASSED"; exit 0; fi
echo "NOT PASSED"; exit 1
