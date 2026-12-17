# CachyOS kernel auto-update for Fedora

This project downloads, installs, and signs CachyOS kernel updates from
[cachyos_actions](https://github.com/yiesko/cachyos_actions) releases on a
Fedora machine, using a MOK key under your control. A systemd timer checks
for new releases twice a week. When a new release exists, it installs only
the kernel package, signs the kernel image and its modules with your key,
and prunes old CachyOS kernels. It never reboots the machine, and it never
touches the stock Fedora kernel, the shim, or the firmware PK, KEK, and db
keys.

## Requirements

- A recent Fedora Workstation or Server installation on x86_64, with
  systemd and dnf
- `curl`, `python3`, `openssl`, `sbsigntools` (`sbverify` and `sbsign`),
  `mokutil`, and `rpm2cpio`/`cpio`. The script checks for all of these
  before it runs.
- Secure Boot is optional. If it is enabled, enroll your own MOK once
  (see below). If it is disabled, the signing step is unnecessary but
  harmless.

## Install

```bash
sudo install -d /usr/local/libexec/cachyos
sudo install -m755 contrib/cachyos-update.sh contrib/fetch-kernel.sh contrib/sign-kernel-mok.sh /usr/local/libexec/cachyos/
sudo install -Dm644 packaging/fedora/systemd/cachyos-update.service packaging/fedora/systemd/cachyos-update.timer /etc/systemd/system/
sudo install -Dm644 packaging/fedora/cachyos-updater.conf.example /etc/cachyos-updater.conf
sudo systemctl daemon-reload
sudo systemctl enable --now cachyos-update.timer
systemctl list-timers cachyos-update.timer
```

Edit `/etc/cachyos-updater.conf` as needed (`VARIANT`, `ISA`, `KEEP`).
The timer runs on Tuesdays and Fridays at 12:00 local time, after the
Monday and Thursday upstream builds have finished. Change `OnCalendar=`
in the timer unit if you prefer a different schedule.

## First kernel (one time, manual)

The updater refuses to sign with a key that has not been enrolled yet, so
install and sign the first kernel manually:

```bash
bash contrib/fetch-kernel.sh cachyos-bore        # Detects the ISA level automatically and verifies hashes.
cd cachyos-cachyos-bore-v2/
sudo dnf install ./kernel-<version>_cachyos_bore_v2-1.x86_64.rpm   # Install only the kernel package, not -devel or -headers.
KVER=$(ls /lib/modules | grep cachyos | sort -V | tail -1); echo "$KVER"
# Extract sign-file from the -devel package. Do not install it with dnf:
mkdir -p ~/.local/share/cachyos-kernels && cd ~/.local/share/cachyos-kernels
rpm2cpio <path-to>/kernel-devel-<version>_cachyos_bore_v2-1.x86_64.rpm | cpio -idmv "./usr/src/kernels/$KVER/scripts/sign-file"
sudo setsebool -P domain_kernel_load_modules on   # SELinux: allow module loading.
sudo bash contrib/sign-kernel-mok.sh --enroll "$KVER"
sudo systemctl reboot
```

On the blue MOK Manager screen, select **Enroll MOK**, then **Continue**,
then **Yes**, and enter the one-time password you set when `mokutil
--import` prompted you in the terminal. Use letters and numbers only,
because the boot keyboard layout may differ from your usual layout. The
script generates `/etc/pki/cachyos-mok/MOK.priv` (mode 600) on first use.
Back it up somewhere safe and offline: if you lose it, you will need to
generate and enroll a fresh key. Never commit it to any repository.

## Day-to-day use

```bash
sudo /usr/local/libexec/cachyos/cachyos-update.sh --check   # Report only. Downloads nothing.
sudo systemctl start cachyos-update.service                # Update now, if an update is available.
journalctl -u cachyos-update -f
```

On each run, the script resolves the latest release and compares its
version and tag with the installed kernel. If the installed kernel is
already current and signed, it exits without downloading anything.
Otherwise, it downloads the release (hash-verified), installs it,
extracts `sign-file`, signs the kernel and its modules, verifies the
result with `sbverify`, prunes kernels beyond `KEEP` (never the running
kernel) together with orphan boot artifacts and stale download and
sign-file caches, and logs everything to the journal. It never reboots
the machine. Reboot manually when you are ready, keeping the previous
kernel and the stock Fedora entries as fallbacks.

## Configuration (`/etc/cachyos-updater.conf`)

| Key | Default | Meaning |
|---|---|---|
| `VARIANT` | `cachyos-bore` | Kernel variant published in the releases |
| `ISA` | *(auto)* | `v1` to `v4`. Leave empty to auto-detect your CPU. |
| `KEEP` | `2` | Number of newest CachyOS kernels to keep |
| `REBOOT` | `never` | Only supported value. Automatic reboot is never allowed. |
| `STATE_DIR` | `/var/lib/cachyos-updater` | Downloads, extracted sign-file cache, and state files |
| `MOKDIR` | `/etc/pki/cachyos-mok` | Location of your MOK key pair |

## Secure Boot and SELinux notes

- Enrollment appends your key to the shim MOK list. It does not modify
  the PK, KEK, or db keys in the firmware, so dual-booting with Windows
  is unaffected. If BitLocker is enabled with a TPM PCR7 protector,
  Windows may ask for its recovery key after an enrollment change, so
  keep that key ready.
- Kernels built before the pipeline enabled SELinux in `CONFIG_LSM`
  need the following boot parameter on their boot entry. Without it,
  rootless Podman containers fail on kernels that do not include
  SELinux in the active LSM list:
  `sudo grubby --update-kernel=<vmlinuz> --args="lsm=lockdown,yama,integrity,selinux,bpf,landlock,ipe"`.
  Newer builds already include SELinux in the active LSM list.

## Trust model

The kernel RPMs produced by this pipeline are unsigned. Their
authenticity rests on HTTPS downloads from GitHub, the SHA256SUMS file
published with each release, and GPG verification of the upstream source
tarballs during the CI build. Review the scripts before running them as
root, and protect the GitHub account that publishes the releases.

## Removal

```bash
sudo systemctl disable --now cachyos-update.timer
sudo rm /etc/systemd/system/cachyos-update.{service,timer}
sudo rm -rf /usr/local/libexec/cachyos /var/lib/cachyos-updater
sudo systemctl daemon-reload
```

To also remove the enrolled MOK, run
`sudo mokutil --delete /etc/pki/cachyos-mok/MOK.der`, reboot, and confirm
**Delete MOK** on the blue MOK Manager screen.
