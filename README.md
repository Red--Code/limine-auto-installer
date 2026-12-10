# Limine Auto Installer for Ubuntu + Btrfs + Snapper

Interactive scripts for installing [Limine](https://limine-bootloader.org/) alongside GRUB on a UEFI Ubuntu system that uses Btrfs and Snapper.

The installer discovers available EFI and Btrfs devices, lets you select the relevant filesystems and Snapper configuration, installs the Limine EFI binary, creates a Limine boot menu, and configures automatic synchronization of Snapper snapshots.

> **Warning:** Bootloader and filesystem changes can make a system unbootable if the wrong devices or subvolumes are selected. Read this documentation before running the installer, keep a working recovery USB available, and back up important data. This project is provided as-is; test it on a non-critical installation first.

## Features

- Interactive device and configuration selection using `whiptail` (or `dialog`, with a numbered terminal fallback).
- Installs Limine alongside the existing Ubuntu/GRUB setup; it does not intentionally remove GRUB.
- Downloads the official Limine binary release at installation time.
- Supports UEFI x86_64 and AArch64 systems.
- Lets you choose the kernel's root-device argument: device path, filesystem UUID, or partition UUID.
- Lets you select the Btrfs root subvolume flags.
- Detects Snapper configurations using `snapper list-configs`, including extensionless config files such as `/etc/snapper/configs/Ario_Tek1`.
- Adds standard Ubuntu kernel entries and entries for Snapper snapshots.
- Creates **writable Btrfs clones** for snapshot boot entries. The original Snapper snapshots are not modified.
- Adds explicit Limine entries for destructive, in-place restoration of each Snapper snapshot. The restore runs from a dedicated initramfs before the installed root is mounted and replaces the configured root subvolume without keeping a backup.
- Uses Limine's `boot():` paths for the EFI-resident kernel and initramfs files.
- Moves the Ubuntu Limine UEFI entry to the front of `BootOrder`, while retaining other entries.
- Periodically refreshes the Limine menu and hooks into Ubuntu kernel package operations.

## Repository contents

| File | Purpose |
| --- | --- |
| `install-limine-snapper.sh` | Interactive installer and system integration setup |
| `update-limine-snapshots.sh` | Generates/refreshes Limine entries and writable snapshot clones |
| `limine-snapper-restore.sh` | Refreshes the Limine menu; restoration itself runs from the boot menu |
| `limine-snapper-restore-initramfs.sh` | Performs the in-place replacement before root mount |
| `build-limine-snapper-restore-initrd.sh` | Builds the dedicated recovery initramfs |

## Requirements and supported setup

The scripts are intended for:

- Ubuntu with a Btrfs root filesystem.
- A UEFI-booted system with EFI variables available.
- A mounted FAT EFI System Partition (ESP), commonly mounted at `/boot/efi`.
- Snapper installed and at least one working Snapper configuration for the Ubuntu root subvolume.
- A conventional Snapper snapshot layout containing directories such as `.snapshots/<number>/snapshot`.
- A working internet connection during installation to download the official Limine binary.

The installer can install missing command-line dependencies through APT. You should still have a current backup and a recovery USB.

### Important limitations

- **UEFI only.** Legacy BIOS/CSM installations are not supported.
- **Secure Boot:** the upstream Limine EFI binary downloaded by this installer is not signed for your machine. Disable Secure Boot, or arrange your own signing and key enrollment before booting Limine.
- **Multi-device Btrfs:** the updater currently mounts the Btrfs top-level using the selected `ROOT_DEVICE` alone. Multi-device Btrfs filesystems may require manual mounting and adaptation; they are not currently supported as a turnkey configuration.
- **ESP must already be mounted.** The installer lists mounted FAT filesystems; it does not automatically identify and mount an unmounted ESP.
- The scripts expect Ubuntu-style kernel and initramfs files in `/boot` (`vmlinuz-*` and `initrd.img-*`).
- The installer fetches the latest Limine binary release. A future upstream release can change independently of this repository.
- Firmware can ignore or reset `BootOrder`. If that happens, use the firmware's one-time boot menu to select **Ubuntu Limine**.
- Snapshot entries are generated only when a snapshot has a usable matching kernel, initramfs, and module tree.

## Quick installation

```bash
sudo apt update
sudo apt install -y git
git clone https://github.com/Red--Code/limine-auto-installer.git
cd limine-auto-installer
sudo bash ./install-limine-snapper.sh
```

Keep both scripts in the same directory when running the installer. It installs the updater to `/usr/local/sbin/update-limine-snapshots`.

## What the installer changes

| Path | Description |
| --- | --- |
| `<ESP>/EFI/ubuntu-limine/` | Limine EFI binary, Limine configuration, and copied kernel/initramfs files |
| `/etc/limine-snapper.conf` | Root-owned installer settings (mode 0600) |
| `/usr/local/sbin/update-limine-snapshots` | Installed snapshot/menu updater |
| `/etc/systemd/system/limine-snapper-update.service` | One-shot refresh service |
| `/etc/systemd/system/limine-snapper-update.timer` | Periodic refresh timer |
| `/etc/kernel/postinst.d/zz-limine-snapper` | Kernel-install hook |
| `/etc/kernel/postrm.d/zz-limine-snapper` | Kernel-removal hook |

The updater owns only the generated sections marked in `limine.conf`; content outside those managed blocks is preserved. The installer backs up an existing Limine configuration before modifying it.

## Useful commands

Check the UEFI entry and boot order:

```bash
sudo efibootmgr -v
```

Check the periodic updater:

```bash
systemctl status limine-snapper-update.timer
systemctl list-timers limine-snapper-update.timer
```

Run a refresh manually:

```bash
sudo /usr/local/sbin/update-limine-snapshots
```

Refresh the Limine menu (also happens automatically every five minutes):

```bash
sudo /usr/local/sbin/update-limine-snapshots
```

To restore a snapshot, reboot and choose **Restore root from Snapper snapshot N (DESTRUCTIVE)** in the Limine menu. The dedicated recovery initramfs runs before Ubuntu mounts the root filesystem. It asks you to type `RESTORE`, deletes the existing configured root subvolume, then creates a writable subvolume from the selected Snapper snapshot at the exact same path. It does **not** create a backup or preserve the previous root. The original Snapper snapshot and the separate `.snapshots` / `.limine-snapshots` container subvolumes are not deleted.

This is destructive and has no automatic rollback: if snapshot creation fails after the old root is deleted, the machine may not boot. Keep a separate recovery USB and backups of important data. The operation refuses to proceed if the target contains nested Btrfs subvolumes.

Inspect the installed settings (root access is required):

```bash
sudo cat /etc/limine-snapper.conf
```

## Troubleshooting

- **No mounted EFI partition found:** mount the correct FAT EFI System Partition, then rerun the installer.
- **The currently mounted root filesystem is not Btrfs:** this installer requires the running Ubuntu root filesystem to be Btrfs.
- **No Snapper configurations found:** run `sudo snapper list-configs` and confirm that the intended configuration is registered and its file exists under `/etc/snapper/configs/`.
- **The Limine entry is not first in BootOrder:** inspect `sudo efibootmgr -v`. Some firmware ignores or rewrites `BootOrder`; select Limine manually from the firmware boot menu.
- **Limine does not boot with Secure Boot enabled:** disable Secure Boot or use a properly signed EFI binary and enrolled keys.
- **A snapshot is missing from the menu:** inspect the updater output. A snapshot is skipped if it is not a Btrfs subvolume or has no matching kernel, initramfs, and module tree.

When asking for help, include the full installer/updater output, `sudo efibootmgr -v`, `sudo snapper list-configs`, and the relevant non-secret parts of `/etc/limine-snapper.conf`. Do not post passwords, recovery keys, or other secrets.

## Credits

- **Project maintainer:** [Red--Code](https://github.com/Red--Code).
- **AI assistance:** [ChatGPT, powered by OpenAI GPT-6](https://chatgpt.com/) assisted with shell-script development, debugging, and this documentation. The scripts should be reviewed and tested by maintainers and users; AI assistance is not a guarantee of correctness.

## Contributing

Bug reports, hardware/firmware compatibility reports, and tested improvements are welcome. Include your Ubuntu release, architecture, boot mode, Btrfs layout (single-device or multi-device), and relevant logs. Please redact UUIDs or other machine-identifying information if you do not want to publish them.

## License

No license file is currently included. Until the repository owner adds a license, assume that normal copyright restrictions apply; do not assume the scripts are licensed for redistribution or modification.

---

## Detailed installation and setup

### 1. Confirm that your system is suitable

The current scripts expect all of the following:

1. Ubuntu is booted in **UEFI mode**.
2. The currently mounted `/` filesystem is Btrfs.
3. Your EFI System Partition is FAT and already mounted (often at `/boot/efi`).
4. Snapper is installed and has a configuration for the root subvolume.
5. The Snapper configuration uses the conventional `.snapshots/<number>/snapshot` layout.
6. The system uses Ubuntu-style `/boot/vmlinuz-*` and `/boot/initrd.img-*` files.

Check the boot mode:

```bash
test -d /sys/firmware/efi && echo "UEFI boot" || echo "Not booted in UEFI mode"
```

Check the root filesystem:

```bash
findmnt -no SOURCE,FSTYPE,FSROOT /
```

Check Snapper:

```bash
sudo snapper list-configs
sudo snapper -c <CONFIG_NAME> list
```

Replace `<CONFIG_NAME>` with the configuration name shown by the first command. Do not type the angle brackets.

Check the EFI mount:

```bash
findmnt -t vfat
```

If the ESP is not mounted, identify the correct EFI System Partition before mounting it. Do not guess the device name. The installer only offers mounted FAT filesystems.

### Secure Boot

The installer downloads the upstream Limine EFI binary. It is not automatically signed with a key trusted by your firmware. The straightforward route is to disable Secure Boot in firmware before attempting to boot Limine. If you need Secure Boot, you must arrange an appropriate signing and key-enrollment process yourself.

### Multi-device Btrfs

The updater currently mounts the top-level Btrfs filesystem using one selected block device. Do not use this as-is for a multi-device Btrfs filesystem; it may need manual mounting and script adaptation.

### 2. Install Git and download the scripts

```bash
sudo apt update
sudo apt install -y git
git clone https://github.com/Red--Code/limine-auto-installer.git
cd limine-auto-installer
```

The installer requires `update-limine-snapshots.sh` to be beside it. Keep both files in this directory.

Optionally inspect the scripts before running them:

```bash
less install-limine-snapper.sh
less update-limine-snapshots.sh
```

### 3. Run the installer

```bash
sudo bash ./install-limine-snapper.sh
```

The installer checks for required tools and installs missing packages through APT. Follow the menus carefully.

### EFI System Partition

Select the FAT EFI partition that is mounted for this Ubuntu installation. Common mount points include `/boot/efi`, `/efi`, and sometimes `/boot`.

### Btrfs root device

Select the Btrfs block device that contains the currently running Ubuntu root filesystem. Verify the device and size shown in the menu.

### Kernel root argument

Choose how Linux should identify the root filesystem:

- **Device path** (for example, `/dev/nvme0n1p2`): explicit device path. This can be useful on systems where UUID-based boot arguments have not worked reliably, but device names can change.
- **Filesystem UUID**: identifies the filesystem by its Btrfs UUID.
- **PARTUUID**: identifies the partition by its partition UUID.

Use the method you have verified works on your machine. The installer does not test all three boot methods for you.

### Ubuntu root subvolume

Choose the subvolume used by the currently running Ubuntu installation. The default is derived from the active root mount. The `subvolid=5` option means the Btrfs top-level and should only be selected if that is actually the intended root.

### Snapper configuration

Select the Snapper configuration that manages the root filesystem you want to boot. Snapper configuration files may be extensionless (for example, `/etc/snapper/configs/root`); the installer uses `snapper list-configs` to discover registered configurations.

### Additional kernel command-line parameters

The installer starts with most of the current kernel command line, excluding root and initramfs-specific fields. Keep or adjust these parameters only if you understand their purpose. Incorrect kernel parameters can prevent booting.

The installer then downloads Limine, copies its EFI binary to the selected ESP, creates the Limine configuration, installs the updater, enables a systemd timer, adds kernel package hooks, generates the initial menu, and attempts to put **Ubuntu Limine** first in UEFI `BootOrder`.

### 4. Verify the installation

Inspect the UEFI entries:

```bash
sudo efibootmgr -v
```

Look for an entry named **Ubuntu Limine** and check whether its boot number appears first in `BootOrder`.

Inspect the Limine files on the ESP. Substitute the actual ESP mount point if it is not `/boot/efi`:

```bash
sudo ls -la /boot/efi/EFI/ubuntu-limine/
sudo less /boot/efi/EFI/ubuntu-limine/limine.conf
```

Check the updater timer:

```bash
systemctl status limine-snapper-update.timer
systemctl list-timers limine-snapper-update.timer
```

Run the updater manually:

```bash
sudo /usr/local/sbin/update-limine-snapshots
```

If your ESP uses a different mount point, use the value of `ESP_MOUNT` in `/etc/limine-snapper.conf` when inspecting the Limine directory.

### 5. Reboot and select Limine

Save your work and reboot. If the firmware follows `BootOrder`, it should start **Ubuntu Limine** first.

If the machine still starts GRUB, open the firmware's one-time boot menu and select **Ubuntu Limine** manually. Some firmware ignores or resets operating-system changes to `BootOrder`.

Do not remove GRUB. It is intentionally left in place as a fallback.

After Limine starts, its menu should include:

- Standard Ubuntu Linux entries for detected kernel/initramfs pairs.
- A Snapper snapshots submenu with normal writable-clone boot entries.
- Separate **DESTRUCTIVE** restore entries that replace the configured root in-place using a dedicated recovery initramfs.

### 6. How snapshot booting works

Snapper's original snapshots are normally read-only. This project does not change those originals.

The updater mounts the Btrfs top-level subvolume, reads Snapper snapshots from its `.snapshots` directory, then creates a writable clone for each eligible snapshot under the configured clone directory (normally `.limine-snapshots/<snapper-config>/<snapshot-id>`). Limine entries boot those clones.

Changes made while booted into a snapshot clone are made to the clone, not to the original Snapper snapshot. The clone is retained for subsequent updater runs; the script does not automatically synchronize changes back to the original snapshot.

The systemd timer runs periodically (after boot and then every five minutes), and Ubuntu kernel package hooks trigger refreshes after kernel installation/removal. The updater also builds or reuses a dedicated initramfs for the currently installed kernel; this recovery image includes the Btrfs userspace tool and a pre-root-mount restore script.

### 7. Troubleshooting

### Installer says no Snapper configurations were found

Run:

```bash
sudo snapper list-configs
sudo ls -la /etc/snapper/configs/
```

The configuration must appear in `snapper list-configs` and its corresponding config file must exist under `/etc/snapper/configs/`. The filename may be either `<name>` or `<name>.conf`.

### No mounted FAT EFI partition is listed

Find the EFI System Partition using `lsblk -f` and your existing mount configuration. Mount the correct partition, then rerun the installer. Do not format it.

### The Limine entry exists but is not first in BootOrder

Run:

```bash
sudo efibootmgr -v
```

If the firmware refuses or resets the order, select Limine from the firmware boot menu. The installer does not delete the GRUB entry.

### Limine menu has no snapshot entries

Run the updater manually and read its output:

```bash
sudo /usr/local/sbin/update-limine-snapshots
```

A snapshot is skipped if its source is not a Btrfs subvolume. Its ordinary writable-clone boot entry may also be skipped if no matching kernel, initramfs, and `/lib/modules/<version>` tree is available. The destructive restore entry uses the current installed recovery kernel.

### The machine does not boot Limine

Use the firmware one-time boot menu to choose the existing Ubuntu/GRUB entry. If necessary, boot from an Ubuntu live USB and repair the boot configuration from there. Keep the ESP and Btrfs data intact while diagnosing the issue.

### Secure Boot error

Disable Secure Boot in firmware or use a Limine EFI binary that you have signed and enrolled correctly.

### 8. Reporting a problem

When opening an issue, include:

- Ubuntu release and kernel version.
- CPU architecture (`uname -m`).
- Whether the machine booted in UEFI mode.
- Whether Btrfs is single-device or multi-device.
- Full installer or updater error output.
- Relevant output from `sudo efibootmgr -v`, `findmnt -no SOURCE,FSTYPE,FSROOT /`, and `sudo snapper list-configs`.

Review output before posting. Redact UUIDs, serial numbers, usernames, hostnames, or other details you do not want public. Never post passwords, recovery keys, or private keys.
