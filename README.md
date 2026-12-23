# zerotouch-provisioning

Unattended workstation provisioning for Linux and Windows, driven from one
inventory file.

## The problem

At a previous job I prepared and imaged 20 to 25 machines a day. Every one of
them was the same routine by hand: click through the installer, pick the
language, set the hostname, skip the product key, wait, then log in and install
the same twelve applications, set the time zone, join the network, and write the
serial number on a sheet of paper.

That routine fails in small, expensive ways. One machine gets a different
locale. One gets the old driver pack. One gets renamed wrong and shows up on the
network as `DESKTOP-4F2K9L`. Nothing records what the machine was before or
after, so when a user says "it's slower than it was", there is nothing to
compare against.

This repository is that routine written down once: an answer file per operating
system, a first-boot script that finishes the job, and a hardware report so
every machine has a before and after.

## What it does

- **Linux path.** Ubuntu 24.04 autoinstall and Rocky 9 kickstart answer files,
  plus a first-boot systemd unit that installs the standard package set, applies
  the baseline (time zone, DNS, ssh), optionally joins the directory, and writes
  a hardware report.
- **Windows path.** An `autounattend.xml` answer file plus a post-install
  PowerShell script that installs the application set through winget (Chocolatey
  as a fallback) and applies baseline registry settings.
- **One inventory.** `inventory/machines.yml` describes each machine type once.
  Both paths are rendered from it, so adding a machine type is one block of YAML
  instead of a new checklist.
- **Hardware report.** `collect-hwinfo.sh` and `Collect-HwInfo.ps1` record what
  the machine actually is, before and after provisioning, as JSON.
- **No credentials in the repo.** No product key, no Microsoft account, no
  domain password, no admin password. Accounts come out locked, and anything
  secret is passed at render time or dropped on the machine out of band.

## Flow

```mermaid
flowchart TD
    A["inventory/machines.yml<br/>one block per machine type"] --> B["scripts/render.py<br/>validate + render"]
    B --> C["autoinstall.yaml<br/>firstboot.env"]
    B --> D["ks.cfg<br/>firstboot.env"]
    B --> E["autounattend.xml<br/>provision.env"]
    C --> F["seed ISO"]
    D --> F
    E --> G["answer media<br/>+ postinstall scripts"]
    F --> H["Ubuntu / Rocky install<br/>unattended"]
    G --> I["Windows 11 install<br/>unattended"]
    H --> J["first boot<br/>packages, baseline, join,<br/>hardware report"]
    I --> K["first logon<br/>winget apps, baseline,<br/>hardware report"]
    J --> L["ready machine<br/>hardware-after.json"]
    K --> L
    L --> M["diff before / after"]
```

## Layout

```
inventory/
  machines.yml                    the only file that describes a machine
  collect/collect-hwinfo.sh       Linux hardware report (JSON)
  collect/Collect-HwInfo.ps1      Windows hardware report (JSON)
scripts/
  render.py                       validate the inventory, render a profile
linux/
  autoinstall/ubuntu-24.04-autoinstall.yaml.tmpl
  kickstart/rocky-9-ks.cfg.tmpl
  firstboot/provision.sh          first boot: packages, baseline, join
  firstboot/zerotouch-firstboot.service
windows/
  autounattend.xml.tmpl
  postinstall/Provision-Workstation.ps1
docs/
  prerequisites.md                what to install, how to build the media
  vm-testing.md                   QEMU commands for all three paths
  adapting.md                     your software list, new profiles, domain join
tests/
  smoke.sh                        render everything and check it parses
```

## Quick start

```bash
python3 -m pip install pyyaml

./scripts/render.py validate          # check the inventory
./scripts/render.py list              # what profiles exist
./scripts/render.py build --all --out out/
```

One profile, with a real admin password hash:

```bash
openssl passwd -6
./scripts/render.py build --profile ubuntu-office --out out/ubuntu-office \
  --admin-password-hash '$6$...'
```

Then build the seed media and boot a VM: see
[docs/prerequisites.md](docs/prerequisites.md) for the `xorriso` commands and
[docs/vm-testing.md](docs/vm-testing.md) for the QEMU command lines.

Changing the software list, adding a profile or turning on domain join is all
in [docs/adapting.md](docs/adapting.md).

## What I actually tested, and what I did not

Being precise about this matters more than the feature list.

| Part | Status |
| --- | --- |
| `render.py validate` | Run. Rejects a broken inventory (duplicate names, unknown OS, bad winget id, bad DNS address, over-long hostname prefix). |
| `render.py build --all` | Run, for all three profiles in the inventory. |
| Rendered answer files parse | Checked on every build: the autoinstall YAML loads and its package list matches the inventory, the kickstart has a `%packages` section, the answer file is well-formed XML with the mapped time zone. |
| `collect-hwinfo.sh` | Run on Linux. Produces valid JSON with disks, filesystems, network, CPU, memory, DMI data. |
| `provision.sh` | `bash -n` only. Not executed against a real first boot. |
| `tests/smoke.sh` | Run. Everything above in one command. |
| Ubuntu autoinstall in a VM | **Not tested.** The answer file follows the documented autoinstall schema but has not been booted here. |
| Rocky kickstart in a VM | **Not tested.** Same. |
| `autounattend.xml` on real Windows setup | **Not tested.** It parses as XML and follows the documented schema; Windows setup has not consumed it. |
| `Provision-Workstation.ps1` | **Not tested.** No Windows machine was available, so it has had no syntax check beyond brace balance. Treat it as documented, not proven. |
| `Collect-HwInfo.ps1` | **Not tested** for the same reason. |
| Domain join | **Not tested.** Needs a directory to join. The script refuses to guess and skips the join when no secret is present. |

The next step is one VM boot per path, which is what `docs/vm-testing.md`
exists for. I would rather publish this with that gap named than claim a green
run I did not have.

## Design notes

**Why an answer file plus a first-boot script, and not one big script.** The
installer can only do so much offline: it cannot install from a repository the
machine is not on yet, and it cannot join a directory before the network is up.
Splitting it means the installer does the partitioning and the base image, and
the first boot does everything that needs a working network.

**Why the account comes out locked.** An answer file with a plaintext password
is the usual shortcut, and it is a credential in a file that gets copied to
every machine. Locked accounts plus a hash passed at render time keeps that out
of version control.

**Why the hardware report is part of provisioning and not a separate tool.**
The report is only useful with a "before" to compare against, and the only
moment you are guaranteed to see the machine before it is provisioned is during
provisioning.

**Why one inventory instead of per-OS configuration.** The failure I was trying
to remove was two lists that drift apart: the Windows checklist and the Linux
checklist. One file cannot drift from itself.

## Requirements

Python 3.8+ with PyYAML to render, `xorriso` to build media, and the
distribution ISOs you intend to install. Full list in
[docs/prerequisites.md](docs/prerequisites.md).

## License

MIT. See [LICENSE](LICENSE).
