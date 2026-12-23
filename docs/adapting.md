# Adapting this to a company's software list

The inventory is the only file you should need to touch. Everything else is
rendered from it.

## Change the software list

Edit the `apps` list of the profile in `inventory/machines.yml`, then
re-render. Names are plain package names on Linux and winget ids on Windows:

```yaml
  - name: win11-office
    os: windows-11
    apps:
      - Google.Chrome
      - Microsoft.Teams
      - Microsoft.Office
```

Find a winget id with `winget search <name>`; the `Id` column is what goes in
the list. `scripts/render.py validate` fails on anything that does not look
like an id, which catches the common mistake of pasting a display name.

## Add a machine type

Copy a profile block and change what differs. That is the whole change:

```yaml
  - name: win11-engineering
    os: windows-11
    hostname_prefix: WS-ENG-
    description: Engineering laptop, heavier toolchain
    apps:
      - Microsoft.VisualStudioCode
      - Git.Git
      - Docker.DockerDesktop
    baseline:
      disable_consumer_features: true
      disable_telemetry: true
```

`./scripts/render.py validate` catches duplicate names, an unknown `os`, an
empty app list, a bad DNS address, and a hostname prefix too long to fit the
15 character Windows limit.

## Add a distribution

Add an entry to `TARGETS` in `scripts/render.py`, point it at a new template,
and add the package manager branch in `linux/firstboot/provision.sh`. The
first-boot script already speaks `apt` (`debian`) and `dnf` (`rhel`); anything
else needs its own branch.

## Domain join

Join is off by default and stays off unless you ask for it:

```yaml
    network:
      join: sssd            # sssd on Debian/Ubuntu, realm on RHEL family
      domain: corp.example.internal
```

Joining needs a credential. It is never read from this repository: the script
looks for `/etc/zerotouch/join.secret` in `user:password` form, and if that
file is missing it logs a warning and skips the join. Put the file on the
machine out of band (a mounted secret, an Ansible step, a manual paste) and the
first boot joins; leave it off and the machine provisions without joining.

## What must never go in this repository

- admin or domain passwords, and password hashes for real accounts
- product keys or activation credentials
- internal hostnames, IP ranges or domain names you do not want public
- anything under `out/`: rendered answer files can contain a password hash

`.gitignore` already excludes `out/`, ISOs and hardware reports.

## Using it at a scale bigger than a USB stick

Nothing here requires a physical medium. Serve the rendered directory over
HTTP and boot the installer with the network source instead
(`ds=nocloud-net;s=http://...` for Ubuntu, `inst.ks=http://...` for Rocky), or
add the same files to your PXE/tftp setup. The first-boot scripts are the same
either way, so the part that does the work does not care how the machine got
its answer file.
