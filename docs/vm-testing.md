# Testing in a VM

Nothing here touches real hardware. Every path below boots the real installer
with the rendered answer file, which is the only way to know an answer file is
right.

## Ubuntu 24.04

```bash
qemu-img create -f qcow2 ubuntu.qcow2 40G

qemu-system-x86_64 -enable-kvm -m 4096 -smp 2 \
  -cdrom ubuntu-24.04-live-server-amd64.iso \
  -drive file=ubuntu.qcow2,if=virtio \
  -drive file=out/ubuntu-office/seed.iso,media=cdrom \
  -nic user,model=virtio-net-pci
```

At the boot menu press `e` on "Try or Install Ubuntu Server", add
`autoinstall` to the kernel line, then `Ctrl-X`. The installer finds
`/autoinstall.yaml` on the seed volume and runs unattended.

Over the network instead of an ISO:

```bash
cd out/ubuntu-office && python3 -m http.server 8000
# kernel args: autoinstall ds=nocloud-net;s=http://10.0.2.2:8000/
```

## Rocky Linux 9

```bash
qemu-img create -f qcow2 rocky.qcow2 30G

qemu-system-x86_64 -enable-kvm -m 3072 -smp 2 \
  -cdrom Rocky-9-latest-x86_64-dvd.iso \
  -drive file=rocky.qcow2,if=virtio \
  -drive file=out/rocky-server/ks.iso,media=cdrom \
  -nic user,model=virtio-net-pci
```

At the boot menu press `e` and append:

```
inst.ks=hd:LABEL=OEMDRV:/ks.cfg
```

## Windows 11

```bash
qemu-img create -f qcow2 win11.qcow2 64G

qemu-system-x86_64 -enable-kvm -m 4096 -smp 4 -machine q35 \
  -drive file=win11.qcow2,if=virtio \
  -cdrom en-us_windows_11.iso \
  -drive file=virtio-win.iso,media=cdrom \
  -drive file=out/win11-office/answer.iso,media=cdrom \
  -nic user,model=virtio-net-pci \
  -tpmdev emulator,id=tpm0 -device tpm-tis,tpmdev=tpm0
```

Two things to know:

1. **The answer file assumes the media is `D:`.** That is what Windows
   assigns to the second CD-ROM in this layout. If your layout differs, change
   the `FirstLogonCommands` path in `windows/autounattend.xml.tmpl` and
   re-render.
2. **Setup may refuse the machine** if the VM has no TPM, less than 4 GB of
   RAM or an old CPU. Either give QEMU a TPM as above, or press Shift-F10 at
   the first setup screen and add the usual `LabConfig` keys in `regedit`.
   That is a test-VM workaround, not something to ship.

Without an answer file Windows setup asks for a product key. With one that
omits `ProductKey` it installs the edition of the ISO without asking.

## What to check once it boots

Linux:

```bash
hostnamectl                       # the profile's hostname
timedatectl                       # the profile's time zone
systemctl status zerotouch-firstboot
cat /var/log/zerotouch-provision.log
ls /var/lib/zerotouch/            # hardware-before.json, hardware-after.json, provisioned
```

Windows, after the provisioning restart:

```powershell
Get-Content C:\ProgramData\zerotouch\provision.log
Get-ChildItem C:\ProgramData\zerotouch\
winget list
Get-TimeZone
```

Then diff the two hardware reports:

```bash
diff <(python3 -m json.tool hw-before.json) <(python3 -m json.tool hw-after.json)
```

A diff that shows a different disk or less RAM than the machine started with
is the useful signal: the install did not go the way the profile said it would.
