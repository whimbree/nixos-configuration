# Getting things back

## Where the copies are

Every copy is made of sanoid's hourly, daily and monthly snapshots (retention:
`modules/snapshot-policy.nix`). copy-freshness checks them daily and sends an
alert if any copy is over three hours old (a day for megakill).

| Data | Lives on | Copies |
|---|---|---|
| bastion SSD: `rpool/safe` (services, microvms, persist, home) | bastion | `ocean/backup/bastion/rpool/safe`, `lake/backup/bastion/rpool/safe` |
| bastion ocean: services, nas, files, public, backup/duplicati | bastion | `lake/backup/bastion/ocean/...` |
| Nextcloud database, as nightly dumps | `ocean/services/nextcloud/db-dumps` (since 2026-11-29; before, `rpool/safe/services/nextcloud/db-dumps`) | in the snapshots of ocean/services and megakill's copy |
| wheatley `rpool/safe` | wheatley | `ocean/backup/wheatley/rpool/safe` |
| megakill `rpool/safe` (home, persist, services) | megakill | `lake/backup/megakill/rpool/safe`, `ocean/backup/megakill/rpool/safe` |
| atlas | atlas | snapshots only; it holds little (`atlas/backup.nix`) |

Not copied anywhere:
- ocean's media, images and downloads
- `lake/data`
- bastion's `microvm-runtime` and `observability-clickhouse` (see
  `bastion/snapshots.nix`)
- anything that never left the house: there is no offsite copy yet.

The copies are `readonly=on` with `mountpoint=none`. Never mount a copy
itself: mount(8) ignores readonly there, and writing to it breaks later
receives. Always mount a **snapshot** of it.

## One file or folder

On the machine that has the data, every dataset shows its snapshots under
`.zfs`:

    ls /services/nextcloud/.zfs/snapshot/
    cp -a /services/nextcloud/.zfs/snapshot/autosnap_<date>_hourly/<path> <where>

From a copy, for example lake's copy of a bastion dataset, mount a snapshot
read-only:

    zfs list -t snapshot -o name,creation lake/backup/bastion/ocean/nas/bree
    sudo mount -t zfs -o ro lake/backup/bastion/ocean/nas/bree@<snap> /mnt
    cp -a /mnt/<path> <where>
    sudo umount /mnt

## A whole dataset

To roll a dataset back on its own machine, for example after a bad upgrade:

    sudo zfs rollback -r <dataset>@<snap>

This destroys every snapshot newer than `<snap>`. Usually it's better to
clone the snapshot and look first:

    sudo zfs clone <dataset>@<snap> <pool>/restore-test

To bring one back from a copy, for example a bastion dataset lost along with
its SSD, send it from the copy into a new name and swap it in once it looks
right:

    # on bastion, from ocean's copy:
    sudo zfs send -L -c ocean/backup/bastion/rpool/safe/services/immich@<snap> \
      | sudo zfs receive -u rpool/safe/services/immich-restored
    sudo zfs set readonly=off rpool/safe/services/immich-restored
    sudo zfs inherit mountpoint rpool/safe/services/immich-restored   # copies have mountpoint=none
    # stop what uses it, rename the old one away, rename this one into place

    # from lake (megakill) to bastion, over the tailnet:
    sudo zfs send -L -c lake/backup/bastion/rpool/safe/services/immich@<snap> \
      | ssh bastion sudo zfs receive -u rpool/safe/services/immich-restored

Before resuming replication after a swap, remember that syncoid only sends
increments of snapshots both sides share. A dataset rebuilt this way needs
its copies' newer snapshots out of the way. That means destroying snapshots,
so look carefully first.

## Nextcloud's database

The nightly dumps (`bastion/hosts/t3/nextcloud.nix`) are complete SQL for the
`nextcloud` database. To check that one restores, without touching anything:
see `scripts/nextcloud-restore-test`. Run it on megakill against lake's copy.

To restore it for real, in the nextcloud VM (linuxserver's image has `occ`):

    # on the VM
    sudo podman exec nextcloud occ maintenance:mode --on
    zstd -dc /ocean/services/nextcloud/db-dumps/nextcloud-<date>.sql.zst \
      | sudo podman exec -i nextcloud-mariadb sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD"'
    sudo podman exec nextcloud occ maintenance:mode --off

The dump recreates the database's tables from scratch. Files on ocean that
are newer than the dump are picked up with `occ files:scan --all`.

## A MicroVM

A VM's system comes from the repo. Its state lives in shares under
`rpool/safe/services/<vm>` or `rpool/safe/microvms/<vm>`, and some VMs keep
`.img` volumes there too. Restore those datasets as above, then:

    sudo microvm -uR <vm>

## A whole host

- **bastion:** reinstall NixOS from the flake. Then receive `rpool/safe`
  back from ocean, or from lake if ocean is gone too. ocean itself has a copy
  on lake only for the datasets listed above.
- **megakill:** reinstall, then receive `rpool/safe` from lake, or from ocean
  if lake went with it.
- **wheatley:** a new VPS, then receive `rpool/safe` from ocean. Its secrets
  are encrypted to the old host key, which is in that copy
  (`persist/etc/ssh`), so put the key back first. Then deploy from bastion.
  For the relay, point `relay.whimsical.cloud` at the new address.
- **atlas:** reinstall it with `docs/atlas.md`, using a new host key.

## A lost passphrase or a broken cryptkey

bastion, wheatley and atlas keep their ZFS key (64 hex characters) inside a
small LUKS partition, `cryptkey`, opened with the passphrase at boot. bastion's
three pools share one key. The hex keys themselves are kept offline, in the
password manager's disaster-recovery note.

| Host | cryptkey device | Pools |
|---|---|---|
| bastion | `/dev/disk/by-uuid/37b2608c-e466-4a86-b629-1570e81e3932` | rpool, ocean, neptune |
| wheatley | `/dev/disk/by-uuid/8cac0f80-8059-47db-b131-f79622453527` | rpool |
| atlas | `/dev/disk/by-partlabel/disk-main-cryptkey` | rpool |

**Read the data without cryptkey** (recovery media, e.g. the NixOS ISO):

    read -rs -p 'hex key: ' k; printf '%s\n' "$k" > /tmp/zfs.key; unset k
    zpool import -N -f rpool
    zfs load-key -L file:///tmp/zfs.key rpool
    zfs mount -a        # or mount single datasets
    rm /tmp/zfs.key     # /tmp on the ISO is RAM

**Rebuild cryptkey** with a new passphrase and the same key, so the host boots
as before. Keep the old UUID (bastion, wheatley): the config finds the device
by it.

    cryptsetup luksFormat --uuid <old uuid> <cryptkey partition>   # atlas: no --uuid
    # (Argon2id, the default. From a small live ISO that runs out of memory,
    # add --pbkdf pbkdf2 and convert once booted: cryptsetup luksConvertKey
    # --pbkdf argon2id <partition>.)
    cryptsetup open <cryptkey partition> cryptkey
    read -rs -p 'hex key: ' k; printf '%s\n' "$k" > /dev/mapper/cryptkey; unset k
    cryptsetup close cryptkey

bastion's and wheatley's swap is keyed from the first 64 bytes of the same
device, so it opens again too; atlas's swap takes a random key at every boot.
