# stupidvice: installing the Miami VPS

stupidvice is a lookout. Its own ntfy and gatus watch wheatley from outside,
so a dead wheatley (relay, headscale, ntfy, gatus) still raises an alarm. It
is also the standby relay: when wheatley stops answering, public traffic fails
over to it (see "Failover" below).
Config: `stupidvice/`. What the rest of the fleet knows about it:
`stupidvice/meta.nix`.

Already done, in the repo:

- the system builds, and a VM test covers its disk layout and boot under BIOS
  and UEFI (`tests/stupidvice-boot.nix`)
- its alerting has a VM test too: ntfy users and tokens, gatus to ntfy, failure
  notices (`tests/stupidvice-services.nix`)
- its SSH host key, which is also its sops identity, sits in
  `~/stupidvice-install` on megakill (`scripts/stupidvice-prepare`)
- `secrets/stupidvice.yaml` is encrypted to that key and holds:
  - the Porkbun keys (copied from the gateway)
  - the ntfy password hashes and tokens
  - your ntfy password for the phone

## 1. Look at the VPS

Boot the provider's rescue system (any Linux with SSH as root), or install
whatever Linux they offer. Then check:

- **The disk:** `lsblk`. If it isn't `/dev/vda`, change `disk` in
  `stupidvice/disko.nix`.
- **The network:** does it get its address by DHCP? Most do. If the provider
  gives a static address and gateway instead, configure them in
  `stupidvice/configuration.nix`. Write the address in the config only;
  never commit a VPS address anywhere else.
- **Memory:** nixos-anywhere boots a small NixOS installer into RAM with
  kexec, and 1 GB is tight. If the kexec step fails or the box stops
  answering, use the provider's NixOS ISO if they have one, and run
  nixos-anywhere against that.

## 2. A one-time tailnet key

On wheatley:

    sudo podman exec headscale headscale preauthkeys create --user bree --expiration 2h

Put the key where the install picks it up, on megakill:

    install -m 600 /dev/stdin ~/stupidvice-install/root/persist/etc/tailscale-authkey <<< 'PASTE-KEY'

The key is used only on the first boot. Delete it afterwards (step 5).

## 3. Install

From /etc/nixos on megakill, which builds the system itself:

    nix run github:nix-community/nixos-anywhere -- \
      --flake .#stupidvice \
      --extra-files ~/stupidvice-install/root \
      --chown /persist/etc/ssh 0:0 \
      --build-on local \
      root@<vps address>

This wipes the disk. It partitions the disk, copies the system and the files
from `~/stupidvice-install/root`, and reboots.

## 4. First boot

Within a couple of minutes:

- it joins the tailnet: `tailscale status` on megakill shows `stupidvice`
- it creates its own DNS record, `stupidvice.whimsical.cloud`, at Porkbun
  (`publish-address`)
- it gets its certificate

Check:

    ssh bree@stupidvice 'systemctl --failed; sudo tailscale ip -4'
    curl https://stupidvice.whimsical.cloud/v1/health    # {"healthy":true}

If nothing joins the tailnet, use the provider's web console. bree's
password works there, and `journalctl -u tailscaled-autoconnect` shows why.
SSH is open only on the tailnet.

## 5. Tell the fleet

In `stupidvice/meta.nix`, set `installed = true;`, `tailnetIp` (the
address `tailscale ip -4` printed) and `uplink` (the interface `ip route get
1.1.1.1` names on it, e.g. `ens3`). Commit and push. After the nightly
upgrades, or by hand:

- **bastion:** `sudo nixos-rebuild switch --flake /etc/nixos#bastion`.
  This adds deploy-stupidvice at 05:30; test it with
  `sudo systemctl start deploy-stupidvice`.
- **wheatley:** `sudo systemctl start deploy-wheatley` on bastion. Its gatus
  then watches stupidvice and its ntfy.

Approve its exit node in headscale (once). On wheatley:

    sudo podman exec headscale headscale nodes list            # stupidvice's ID
    sudo podman exec headscale headscale nodes approve-routes \
      --identifier <ID> --routes 0.0.0.0/0,::/0

Then it shows up as an exit node next to wheatley's, e.g.
`tailscale set --exit-node=stupidvice` on megakill or in the phone app. One
vCPU limits it to maybe a couple of hundred Mbit/s.

Then clean up:

    ssh bree@stupidvice sudo rm /persist/etc/tailscale-authkey
    rm -rf ~/stupidvice-install

The host key lives on stupidvice now. To rebuild the box from scratch later,
make a fresh key with `scripts/stupidvice-prepare`, replace `&stupidvice` in
`.sops.yaml`, and run `sops updatekeys secrets/stupidvice.yaml`.

## 6. The phone

In the ntfy app, add the server `https://stupidvice.whimsical.cloud` with
user `bree` and the password from:

    sops -d --extract '["ntfy-bree-password"]' secrets/stupidvice.yaml

Subscribe to `monitoring` there too, next to the one on ntfy.whimsical.cloud.

Test it from stupidvice:

    sudo systemctl start ntfy-unit-result@test.service

That sends a notice, "stupidvice: test succeeded". The phone should buzz.

## What it watches

These checks run every minute and alert after 3 failures (`stupidvice/gatus.nix`):

- **wheatley:** ping over the tailnet, headscale, ntfy, and the status page
- **the relay path:** git SSH on 22, plus one site per domain (bspwr.com,
  bree.zip, chat.gaybottoms.org)

wheatley watches back: it pings stupidvice and checks its ntfy.

## Failover

stupidvice is a second relay (`edge.nix`, `standby`). bastion keeps a second
tunnel to it (`wg-edge2`), and it carries the same sites and forwarded ports as
wheatley, with visitors' real addresses.

Public DNS points at one relay at a time. A check pings each relay over its
tunnel every 15 seconds on bastion and every 30 seconds on the gateway
(`bastion/lib/edge-active-relay.nix`). When wheatley has missed 4 in a row and
stupidvice answers:

- **bastion** sends the VMs' internet traffic through stupidvice, within about
  a minute
- **the gateway's DDNS** points the domains at stupidvice, within about two
  minutes; with the 60-second TTL, visitors follow within about three to four
- **coturn and LiveKit** pick up the new address within 30 seconds of the
  record changing

Once wheatley has answered 4 checks in a row, everything goes back.

Checking it once stupidvice is installed and enabled:

    ssh bastion 'cat /run/edge-failover/active; ip route show table 2047'
    ssh bastion sudo wg show wg-edge2
    curl -s --resolve bspwr.com:443:$(dig +short stupidvice.whimsical.cloud @1.1.1.1) https://bspwr.com -o /dev/null -w '%{http_code}\n'

Remote unlock works through either relay:
`ssh -J stupidvice root@10.100.0.6` when wheatley is down.

Not covered by failover: headscale (wheatley). Existing tailnet connections
keep working without it, but new devices can't join until it's back.
