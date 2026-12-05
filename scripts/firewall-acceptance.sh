#!/usr/bin/env bash
# Firewall acceptance tests: what each host and VM may and may not reach,
# tested by behaviour, so the same checks hold across the move from iptables
# to nftables. Run from megakill (an admin device on the tailnet, on the home
# network):
#
#   bash scripts/firewall-acceptance.sh            # reachability, no root
#   bash scripts/firewall-acceptance.sh --exit     # + each exit node (megakill
#                                                  #   routes through it briefly)
#   bash scripts/firewall-acceptance.sh --tables   # + nftables tables (sudo)
#   bash scripts/firewall-acceptance.sh --killswitch # --exit + airvpn-sweden's
#                                                  #   kill switch (its exit is
#                                                  #   down ~20 s)
#
# PASS: as intended. FAIL: a boundary or a service is broken. ERROR: the test
# itself could not decide. Exit status: 0 only without FAIL and ERROR.
set -uo pipefail
export LC_ALL=C

EXIT=0 TABLES=0 KILL=0
for a in "$@"; do case $a in --exit) EXIT=1;; --killswitch) EXIT=1 KILL=1;; --tables) TABLES=1;; *) echo "unknown: $a"; exit 2;; esac; done

# Addresses (tailnet; VMs on bastion's internal network; public).
BASTION=100.64.0.4 WHEATLEY=100.64.0.3 ATLAS=100.64.0.12 MEGAKILL=100.64.0.10
OBS_TS=100.64.0.7 SWEDEN_TS=100.64.0.1
BASTION_LAN=192.168.69.59 RELAY_PUBLIC=199.195.253.35 STANDBY_PUBLIC=45.61.187.113
GATEWAY=10.0.0.1 BLOG=10.0.1.3 FORGEJO=10.0.3.8 NEXTCLOUD=10.0.3.2 OBSERVABILITY=10.0.3.9
SWEDEN=10.0.1.1
HOST_END=10.0.0.0 # bastion's end of every VM link

passes=0 fails=0 errors=0 skips=0
pass()  { printf '  PASS   %s\n' "$*"; passes=$((passes + 1)); }
fail()  { printf '  FAIL   %s\n' "$*"; fails=$((fails + 1)); }
error() { printf '  ERROR  %s\n' "$*"; errors=$((errors + 1)); }
skip()  { printf '  SKIP   %s\n' "$*"; skips=$((skips + 1)); }

# Probes, locally or on a host/VM over SSH. Each prints OK or NO.
PROBES='tcp() { timeout 4 bash -c "</dev/tcp/$1/$2" 2>/dev/null && echo OK || echo NO; }
ping1() { ping -c1 -W3 "$1" >/dev/null 2>&1 && echo OK || echo NO; }'
eval "$PROBES"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)
on() { local h=$1; shift; "${SSH[@]}" "$h" "$PROBES; $*" 2>/dev/null; }
vm() { local ip=$1; shift; "${SSH[@]}" -J bastion "admin@$ip" "$PROBES; $*" 2>/dev/null; }
# expect description want(OK|NO) got
expect() {
  case $3 in
    "$2") pass "$1" ;;
    OK|NO) fail "$1: got $3, want $2" ;;
    *) error "$1: no answer (${3:0:60})" ;;
  esac
}
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" 2>/dev/null; }
# The public address a request leaves from (extra curl options, e.g. a SOCKS
# proxy); empty unless it looks like an IPv4 address. Two services: some
# block VPN addresses.
pubip() {
  local u r
  for u in https://api.ipify.org https://ifconfig.me; do
    r=$(curl -s --max-time 10 "$@" "$u" 2>/dev/null)
    [[ "$r" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && { echo "$r"; return; }
  done
}

echo "== 1. From megakill (admin) over the tailnet"
expect "bastion ssh" OK "$(tcp $BASTION 22)"
expect "bastion smb" OK "$(tcp $BASTION 445)"
expect "bastion nfs" OK "$(tcp $BASTION 2049)"
expect "bastion socks" OK "$(tcp $BASTION 1080)"
expect "bastion llmnr (not served on the tailnet)" NO "$(tcp $BASTION 5355)"
expect "bastion rpcbind (not served on the tailnet)" NO "$(tcp $BASTION 111)"
expect "wheatley ssh" OK "$(tcp $WHEATLEY 22)"
expect "wheatley socks" OK "$(tcp $WHEATLEY 1080)"
expect "wheatley llmnr" NO "$(tcp $WHEATLEY 5355)"
expect "atlas ssh" OK "$(tcp $ATLAS 22)"
expect "atlas llmnr" NO "$(tcp $ATLAS 5355)"
expect "observability otlp" OK "$(tcp $OBS_TS 4317)"
c=$(http https://headplane.whimsical.cloud/admin/)
[ "$c" = 302 ] && pass "headplane (tailnet only) answers" || fail "headplane: $c"
for h in blog.bspwr.com immich.bspwr.com; do
  c=$(http --resolve "$h:443:$BASTION" "https://$h/")
  [ "$c" = 200 ] && pass "$h via bastion's tailnet address" || fail "$h via tailnet: $c"
done

echo "== 2. Public side (relays)"
for h in blog.bspwr.com nextcloud.bspwr.com git.bspwr.com headscale.whimsical.cloud ntfy.whimsical.cloud; do
  c=$(http --resolve "$h:443:$RELAY_PUBLIC" "https://$h/")
  case $c in 200|302) pass "$h via the relay ($c)";; *) fail "$h via the relay: $c";; esac
done
b=$(timeout 6 bash -c "exec 3<>/dev/tcp/$RELAY_PUBLIC/2222; head -c 10 <&3" 2>/dev/null | tr -d '\r\n')
[ "$b" = SSH-2.0-Go ] && pass "relay :2222 is forgejo's git SSH" || fail "relay :2222 answered '$b'"
expect "relay :22 closed (kept free for the honeypot)" NO "$(tcp $RELAY_PUBLIC 22)"
c=$(http --resolve "blog.bspwr.com:443:$STANDBY_PUBLIC" https://blog.bspwr.com/)
[ "$c" = 200 ] && pass "blog via the standby relay" || skip "standby relay not serving ($c)"

echo "== 3. Between hosts (tailnet ACLs and host firewalls)"
expect "bastion -> wheatley ssh (deploys, backups)" OK "$(on bastion tcp $WHEATLEY 22)"
expect "bastion -> atlas ssh (deploys)" OK "$(on bastion tcp $ATLAS 22)"
expect "bastion -> megakill ssh (backup pulls)" OK "$(on bastion tcp $MEGAKILL 22)"
expect "bastion -> observability otlp" OK "$(on bastion tcp $OBS_TS 4317)"
expect "bastion -> airvpn-sweden ssh" NO "$(on bastion tcp $SWEDEN_TS 22)"
expect "wheatley -> bastion ping (gatus)" OK "$(on wheatley ping1 $BASTION)"
expect "wheatley -> megakill ping (gatus)" OK "$(on wheatley ping1 $MEGAKILL)"
expect "wheatley -> bastion ssh" NO "$(on wheatley tcp $BASTION 22)"
expect "atlas -> wheatley ping (gatus)" OK "$(on atlas ping1 $WHEATLEY)"
expect "atlas -> bastion ssh" NO "$(on atlas tcp $BASTION 22)"

echo "== 4. VMs on bastion"
expect "observability -> bastion ssh (tailnet)" NO "$(vm $OBSERVABILITY tcp $BASTION 22)"
expect "observability -> megakill ssh (tailnet)" NO "$(vm $OBSERVABILITY tcp $MEGAKILL 22)"
expect "blog -> bastion nfs (not an NFS client)" NO "$(vm $BLOG tcp $HOST_END 2049)"
expect "nextcloud -> bastion nfs (NFS client)" OK "$(vm $NEXTCLOUD tcp $HOST_END 2049)"
expect "blog -> bastion ssh on its link" NO "$(vm $BLOG tcp $HOST_END 22)"
expect "gateway -> blog http (proxied)" OK "$(vm $GATEWAY tcp $BLOG 80)"
expect "gateway -> blog ssh (not a proxied backend)" NO "$(vm $GATEWAY tcp $BLOG 22)"
expect "nextcloud -> gateway https (its internal names)" OK "$(vm $NEXTCLOUD tcp $GATEWAY 443)"
expect "blog -> gateway https (no reason to)" NO "$(vm $BLOG tcp $GATEWAY 443)"
expect "blog -> wheatley ssh through bastion (would pass as tag:bastion)" NO "$(vm $BLOG tcp $WHEATLEY 22)"
ip=$(vm $BLOG "curl -s --max-time 10 https://api.ipify.org")
[ "$ip" = "$RELAY_PUBLIC" ] && pass "blog's outbound traffic leaves through the relay" \
  || fail "blog's outbound address: '${ip:-none}', want $RELAY_PUBLIC"
# Anti-spoofing: blog sends pings to forgejo from an address that isn't its
# own. None may arrive, and bastion logs them.
echos() { vm $FORGEJO "awk '/^Icmp:/ && \$3 ~ /^[0-9]+\$/ {print \$3}' /proc/net/snmp" | tail -1; }
before=$(echos); since=$(on bastion date +%s)
vm $BLOG 'dev=$(ip -o route get 10.0.3.8 | sed -n "s/.* dev \([^ ]*\).*/\1/p");
  sudo -n ip addr add 10.0.3.251/32 dev "$dev" &&
  { ping -c3 -W1 -I 10.0.3.251 10.0.3.8 >/dev/null 2>&1; sudo -n ip addr del 10.0.3.251/32 dev "$dev"; }' >/dev/null
after=$(echos)
if [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]]; then
  [ "$after" = "$before" ] && pass "spoofed pings from blog never reached forgejo" \
    || fail "spoofed pings arrived at forgejo ($before -> $after)"
else error "could not read forgejo's ICMP counters"; fi
logged=$(on bastion "journalctl -k --since @$since -o cat | grep -c 'vm-spoof: '")
[ "${logged:-0}" -gt 0 ] && pass "bastion logged the spoofed packets (vm-spoof:)" \
  || fail "no vm-spoof log entry on bastion"

echo "== 5. Port forwards on the home network"
for p in 5151 5252 4949; do
  ip=$(pubip --socks5-hostname "$BASTION_LAN:$p")
  home=$(pubip)
  if [ -z "$ip" ]; then fail "socks $BASTION_LAN:$p gives no answer"
  elif [ "$ip" = "$home" ]; then fail "socks :$p leaves from the home address"
  else pass "socks :$p leaves through its VPN ($ip)"; fi
done

if [ "$EXIT" = 1 ]; then
  echo "== 6. Exit nodes (megakill routes through each, briefly)"
  home=$(pubip)
  # airvpn-sweden's VPN address, as its SOCKS proxy sees it.
  sweden=$(pubip --socks5-hostname "$BASTION_LAN:5151")
  tailscale set --advertise-exit-node=false
  for n in atlas:$STANDBY_PUBLIC wheatley:$RELAY_PUBLIC bastion:$home airvpn-sweden:$sweden; do
    name=${n%%:*} want=${n#*:}
    tailscale set --exit-node="$name"; sleep 6
    c=$(http https://example.org); ip=$(pubip)
    [ -n "$want" ] && [ "$c" = 200 ] && [ "$ip" = "$want" ] && pass "exit node $name ($ip)" || fail "exit node $name: http $c, ip '$ip', want '$want'"
    [ "$name" = bastion ] && expect "through bastion as exit node: no VM directly (blog:80)" NO "$(tcp $BLOG 80)"
    if [ "$name" = airvpn-sweden ]; then
      p=$(tailscale ping -c 3 airvpn-sweden 2>&1 | tail -1)
      [[ "$p" == *"via 192.168.69.59:"* ]] && pass "airvpn-sweden direct from home (bastion's forward)" \
        || fail "airvpn-sweden not direct from home: $p"
      if [ "$KILL" = 1 ]; then
        # Kill switch: without the link into wg-ns, or without the tunnel,
        # exit traffic must go nowhere, above all not out through the house.
        vm $SWEDEN 'sudo -n systemctl stop vpn-exit-link' >/dev/null
        ip=$(pubip); [ -z "$ip" ] && pass "kill switch: no link into wg-ns, no way out" \
          || fail "kill switch: without the link, traffic left as $ip"
        vm $SWEDEN 'sudo -n systemctl start vpn-exit-link; sudo -n ip -n wg-ns link set wg0 down' >/dev/null
        ip=$(pubip); [ -z "$ip" ] && pass "kill switch: tunnel down, no way out" \
          || fail "kill switch: with the tunnel down, traffic left as $ip"
        vm $SWEDEN 'sudo -n ip -n wg-ns link set wg0 up; sudo -n ip -n wg-ns route replace default dev wg0' >/dev/null
        sleep 3
        [ "$(pubip)" = "$want" ] && pass "airvpn-sweden exit back after the kill-switch test" \
          || fail "airvpn-sweden exit did not come back after the kill-switch test"
        s=$(vm $SWEDEN "systemctl is-active sockd dns-wg | xargs")
        [ "$s" = "active active" ] && pass "SOCKS and DNS survived the kill-switch test" \
          || fail "after the kill-switch test: sockd/dns-wg: $s"
      fi
    fi
  done
  tailscale set --exit-node= --advertise-exit-node=true; sleep 2
  [ "$(pubip)" = "$home" ] && pass "megakill back on its own route" \
    || fail "megakill did not get its own route back"
else skip "exit nodes (--exit)"; fi

if [ "$TABLES" = 1 ]; then
  echo "== 7. nftables: each host has exactly its declared tables (sudo on each)"
  for h in atlas wheatley; do
    t=$(ssh -t "$h" 'sudo nft list tables' 2>/dev/null | tr -d '\r' | sort | xargs)
    want="table inet dns-guard table inet nixos-fw table inet tailscale table ip edge"
    [ "$t" = "$want" ] && pass "$h: $t" || fail "$h tables: $t"
  done
else skip "nftables tables (--tables)"; fi

echo
echo "$passes passed, $fails failed, $errors inconclusive, $skips skipped"
[ "$fails" = 0 ] && [ "$errors" = 0 ] && { echo "ALL PASSED"; exit 0; }
echo "NOT PASSED"; exit 1
