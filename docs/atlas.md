# atlas: installing the Miami VPS

atlas is a lookout. Its own ntfy and gatus watch wheatley from outside,
so a dead wheatley (relay, headscale, ntfy, gatus) still raises an alarm. It
is also the standby relay: when wheatley stops answering, public traffic fails
over to it (see "Failover" below).
Config: `atlas/`. What the rest of the fleet knows about it:
`atlas/meta.nix`.

Already done, in the repo:

- the system builds, and a VM test covers its disk layout and boot under BIOS
  and UEFI (`tests/atlas-boot.nix`)
- its alerting has a VM test too: ntfy users and tokens, gatus to ntfy, failure
  notices (`tests/atlas-services.nix`)
- its SSH host key, which is also its sops identity, sits in
  `~/atlas-install` on megakill (`scripts/atlas-prepare`)
- `secrets/atlas.yaml` is encrypted to that key and holds:
  - the Porkbun keys (copied from the gateway)
  - the ntfy password hashes and tokens
  - your ntfy password for the phone

## 1. Look at the VPS

Boot the provider's rescue system (any Linux with SSH as root), or install
whatever Linux they offer. Then check:

- **The disk:** `lsblk`. If it isn't `/dev/vda`, change `disk` in
  `atlas/disko.nix`.
- **The network:** does it get its address by DHCP? Most do. If the provider
  gives a static address and gateway instead, configure them in
  `atlas/configuration.nix`. Write the address in the config only;
  never commit a VPS address anywhere else.
- **Memory:** nixos-anywhere boots a small NixOS installer into RAM with
  kexec, and 1 GB is tight. If the kexec step fails or the box stops
  answering, use the provider's NixOS ISO if they have one, and run
  nixos-anywhere against that.

## 2. A one-time tailnet key

On wheatley:

    sudo podman exec headscale headscale preauthkeys create --user bree --expiration 2h

Put the key where the install picks it up, on megakill:

    install -m 600 /dev/stdin ~/atlas-install/root/persist/etc/tailscale-authkey <<< 'PASTE-KEY'

The key is used only on the first boot. Delete it afterwards (step 5).

## 3. Install

1 GB of RAM is too little for nixos-anywhere's usual route, which first
replaces the running Linux with an installer held in RAM (kexec): it runs
out of memory. Instead, boot the provider's NixOS ISO (BuyVM: Stallion, ISO
library, then boot from CD), set a root password in its console
(`sudo passwd root`), and install onto it, skipping kexec.

The disk is encrypted like wheatley's (atlas/disko.nix). Put the passphrase in
a file only you can read, for the install only:

    (umask 077; read -rs -p 'atlas disk passphrase: ' p; printf %s "$p" > ~/atlas-install/passphrase)

Then, from /etc/nixos on megakill, which builds the system itself:

    SSHPASS=<live root password> nix run github:nix-community/nixos-anywhere -- \
      --env-password \
      --phases disko,install \
      --flake .#atlas \
      --disk-encryption-keys /tmp/secret.key ~/atlas-install/passphrase \
      --extra-files ~/atlas-install/root \
      --chown /persist/etc/ssh 0:0 \
      --chown /persist/etc/secrets 0:0 \
      --build-on local \
      --no-substitute-on-destination \
      root@<vps address>

This wipes the disk, partitions and encrypts it, and copies the system and
the files from `~/atlas-install/root`. Then, on the live system:

    umount -R /mnt; zpool export rpool

unmount the ISO in the panel, and reboot. Delete `~/atlas-install/passphrase`.

Formatting with Argon2id (the passphrase's key derivation, atlas/disko.nix)
needs about half the RAM, and the live ISO on 1 GB ran out (2026-11-28). If it
does, set `extraFormatArgs = [ "--pbkdf" "pbkdf2" ];` on cryptkey for the
install, and once atlas is up and unlocked, convert in place:

    sudo systemctl stop opentelemetry-collector gatus ntfy-sh nginx
    sudo cryptsetup luksConvertKey --pbkdf argon2id /dev/disk/by-partlabel/disk-main-cryptkey
    sudo systemctl start nginx ntfy-sh gatus opentelemetry-collector

## 4. First boot

It stops at the passphrase, like wheatley. From megakill:

    ssh atlas-unlock            # megakill's ssh config: root@atlas.whimsical.cloud

It goes straight to the passphrase prompt: the initrd's SSH allows nothing
else (modules/initrd-ssh-lockdown.nix). Use a terminal (plain `ssh` gives
you one): a login without one answers the prompt with an empty passphrase
and uses up an attempt. Or type it in the VNC console. atlas.whimsical.cloud only exists once
atlas has published it; before that, `ssh -o HostKeyAlias=atlas-initrd
root@<vps address>`.


Once it is unlocked, within a couple of minutes:

- it joins the tailnet: `tailscale status` on megakill shows `atlas`
- it creates its own DNS record, `atlas.whimsical.cloud`, at Porkbun
  (`publish-address`)
- it gets its certificate

Check:

    ssh bree@atlas 'systemctl --failed; sudo tailscale ip -4'
    curl https://atlas.whimsical.cloud/v1/health    # {"healthy":true}

If nothing joins the tailnet, use the provider's web console. bree's
password works there, and `journalctl -u tailscaled-autoconnect` shows why.
SSH is open only on the tailnet.

## 5. Tell the fleet

In `atlas/meta.nix`, set `installed = true;`, `tailnetIp` (the
address `tailscale ip -4` printed) and `uplink` (the interface `ip route get
1.1.1.1` names on it, e.g. `ens3`). Commit and push. After the nightly
upgrades, or by hand:

- **bastion:** `sudo nixos-rebuild switch --flake /etc/nixos#bastion`.
  This adds deploy-atlas at 05:30; test it with
  `sudo systemctl start deploy-atlas`.
- **wheatley:** `sudo systemctl start deploy-wheatley` on bastion. Its gatus
  then watches atlas and its ntfy.

Approve its exit node in headscale (once). On wheatley:

    sudo podman exec headscale headscale nodes list            # atlas's ID
    sudo podman exec headscale headscale nodes approve-routes \
      --identifier <ID> --routes 0.0.0.0/0,::/0

Then it shows up as an exit node next to wheatley's, e.g.
`tailscale set --exit-node=atlas` on megakill or in the phone app. One
vCPU limits it to maybe a couple of hundred Mbit/s.

Then clean up:

    ssh bree@atlas sudo rm /persist/etc/tailscale-authkey
    rm -rf ~/atlas-install

The host key lives on atlas now. To rebuild the box from scratch later,
make a fresh key with `scripts/atlas-prepare`, replace `&atlas` in
`.sops.yaml`, and run `sops updatekeys secrets/atlas.yaml`.

## 6. The phone

In the ntfy app, add the server `https://atlas.whimsical.cloud` with
user `bree` and the password from:

    sops -d --extract '["ntfy-bree-password"]' secrets/atlas.yaml

Subscribe to `monitoring` there too, next to the one on ntfy.whimsical.cloud.

Test it from atlas:

    sudo systemctl start ntfy-unit-result@test.service

That sends a notice, "atlas: test succeeded". The phone should buzz.

## What it watches

These checks run every minute and alert after 3 failures (`atlas/gatus.nix`):

- **wheatley:** ping over the tailnet, headscale, ntfy, and the status page
- **the relay path:** git SSH on 22, plus one site per domain (bspwr.com,
  bree.zip, chat.gaybottoms.org)

wheatley watches back: it pings atlas and checks its ntfy.

## Failover

atlas is a second relay (`edge.nix`, `standby`). bastion keeps a second
tunnel to it (`wg-edge2`), and it carries the same sites and forwarded ports as
wheatley, with visitors' real addresses.

Public DNS points at one relay at a time. A check pings each relay over its
tunnel every 15 seconds on bastion and every 30 seconds on the gateway
(`bastion/lib/edge-active-relay.nix`). When wheatley has missed 4 in a row and
atlas answers:

- **bastion** sends the VMs' internet traffic through atlas, within about
  a minute
- **the gateway's DDNS** points the domains at atlas, within about two
  minutes; with the 60-second TTL, visitors follow within about three to four
- **coturn and LiveKit** pick up the new address within 30 seconds of the
  record changing

Once wheatley has answered 4 checks in a row, everything goes back.

Checking it once atlas is installed and enabled:

    ssh bastion 'cat /run/edge-failover/active; ip route show table 2047'
    ssh bastion sudo wg show wg-edge2
    curl -s --resolve bspwr.com:443:$(dig +short atlas.whimsical.cloud @1.1.1.1) https://bspwr.com -o /dev/null -w '%{http_code}\n'

Remote unlock works through either relay:
`ssh -J atlas root@10.100.0.6` when wheatley is down.

Not covered by failover: headscale (wheatley). Existing tailnet connections
keep working without it, but new devices can't join until it's back.
