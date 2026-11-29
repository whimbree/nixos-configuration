# What the rest of the fleet needs to know about stupidvice, the Miami VPS.
# Its own config lives next to this file; docs/stupidvice.md is the install
# runbook.
#
# installed: flip to true once it is installed and on the tailnet. Until
#   then nothing else refers to it: wheatley's gatus doesn't watch it and
#   bastion doesn't deploy to it (both would only fail).
{
  installed = false;

  # Its Tailscale IPv4 address, from `tailscale ip -4` on it after it joins.
  # bastion deploys to it by address: its deploy key is only accepted from
  # bastion's IPv4 address, and names can resolve to IPv6.
  tailnetIp = null;

  # Public name of its ntfy server, published by the box itself
  # (stupidvice/dns.nix): alerts must reach the phone while wheatley, and
  # with it ntfy.whimsical.cloud and headscale, is down.
  publicName = "stupidvice.whimsical.cloud";

  # Its internet-facing interface (`ip route get 1.1.1.1` on it), for the
  # standby relay (edge.nix). Known only once installed; null keeps the
  # relay off.
  uplink = null;
}
