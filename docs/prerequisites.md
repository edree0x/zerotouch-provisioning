# Prerequisites

## What you need to render a profile

| Thing | Why | Notes |
| --- | --- | --- |
| Python 3.8+ | `scripts/render.py` | Any OS; it only reads the inventory and writes files |
| PyYAML | reads `inventory/machines.yml` | `python3 -m pip install pyyaml` |
| `xorriso` (or `genisoimage` / `mkisofs`) | builds the seed ISO | `apt install xorriso`, `dnf install xorriso`, `brew install xorriso` |
| Bash 4+ | the Linux first-boot script | already on every target distro |

`./tests/smoke.sh` needs nothing beyond the above. It renders all profiles,
checks the answer files parse, and runs the Linux hardware collector.

## What you need to actually install a machine

| Path | Media | Notes |
| --- | --- | --- |
| Ubuntu 24.04 LTS | server or desktop ISO | both support autoinstall |
| Rocky Linux 9 | DVD ISO | the minimal ISO does not carry the installer packages |
| Windows 11 | install ISO | add `virtio-win.iso` when the target is QEMU/KVM |

No product key, Microsoft account or domain credential is needed by anything
in this repository. Windows licensing belongs to the machine's owner; the
answer file simply omits `ProductKey`, which is the same as clicking "I don't
have a product key" during a manual install.

## Build the seed media

Rendered files land in `out/<profile>/`. Put them at the root of a small ISO.

```bash
./scripts/render.py build --profile ubuntu-office --out out/ubuntu-office

# Ubuntu: the installer looks for /autoinstall.yaml on any attached volume
xorriso -as mkisofs -o out/ubuntu-office/seed.iso -V CIDATA -J -R \
  out/ubuntu-office/autoinstall.yaml \
  out/ubuntu-office/firstboot.env \
  linux/firstboot/provision.sh \
  linux/firstboot/zerotouch-firstboot.service
```

The `provision.sh` and unit file must keep their names: the answer file copies
them off the media by path.

```bash
# Rocky: a volume labelled OEMDRV is mounted as the kickstart source
./scripts/render.py build --profile rocky-server --out out/rocky-server
xorriso -as mkisofs -o out/rocky-server/ks.iso -V OEMDRV -J -R \
  out/rocky-server/ks.cfg \
  out/rocky-server/firstboot.env \
  linux/firstboot/provision.sh \
  linux/firstboot/zerotouch-firstboot.service
```

```bash
# Windows: autounattend.xml must sit at the root of a removable volume, and
# the provisioning folder must keep the repository's relative layout so the
# post-install script can find the hardware collector.
./scripts/render.py build --profile win11-office --out out/win11-office
mkdir -p out/win11-office/media
cp out/win11-office/autounattend.xml out/win11-office/provision.env out/win11-office/media/
cp -r windows/postinstall out/win11-office/media/
mkdir -p out/win11-office/media/inventory
cp -r inventory/collect out/win11-office/media/inventory/
xorriso -as mkisofs -o out/win11-office/answer.iso -V ANSWER -J -R out/win11-office/media
```

## Admin password

The rendered admin account is locked (`password: "!"` on Ubuntu, `--lock` on
Rocky, an empty password on the Windows lab flow). To hand the machine a real
password at install time, pass a crypt hash:

```bash
python3 -c 'import crypt; print(crypt.crypt("correct-horse", crypt.mksalt(crypt.METHOD_SHA512)))'
./scripts/render.py build --profile ubuntu-office --out out/ubuntu-office \
  --admin-password-hash '$6$...'
```

`crypt` was removed from the Python standard library in 3.13, so on a newer
interpreter use `openssl passwd -6` instead. Do not commit the hash.
