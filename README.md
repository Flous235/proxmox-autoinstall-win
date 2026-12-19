# Proxmox Auto-Install Assistant for Windows

![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B%20%7C%207%2B-5391FE?logo=powershell&logoColor=white)
![Platform](https://img.shields.io/badge/Platform-Windows-0078D6?logo=windows&logoColor=white)
![Dependencies](https://img.shields.io/badge/Dependencies-None%20(Zero)-success)
![Mode](https://img.shields.io/badge/Fetch%20Mode-ISO%20Embed%20Only-orange)

A **zero-dependency, pure PowerShell** port of the core ISO workflow from Proxmox's official [`proxmox-auto-install-assistant`](https://github.com/proxmox/pve-installer). It embeds your `answer.toml` (and an optional `proxmox-first-boot` executable) directly into a Proxmox installation ISO on Windows — **without `xorriso.exe`, WSL, Docker, or C# compilation**.

---

## Table of Contents

- [Features](#features)
- [Requirements](#requirements)
- [Quick Start](#quick-start)
- [Commands & Parameters](#commands--parameters)
  - [`prepare-iso`](#prepare-iso)
  - [`inspect-iso`](#inspect-iso)
  - [`validate-answer`](#validate-answer)
  - [`help`](#help)
- [Example `answer.toml`](#example-answertoml)
  - [Filter Glob Syntax](#filter-glob-syntax)
- [Writing the Prepared ISO to a USB Drive](#writing-the-prepared-iso-to-a-usb-drive)
- [How It Works](#how-it-works)
- [Troubleshooting](#troubleshooting)
  - [Installer fails with `no filter defined`](#installer-fails-with-no-filter-defined)
  - [Finding exact `udev` disk/NIC properties](#finding-exact-udev-disknic-properties)
  - [Script execution blocked by PowerShell Execution Policy](#script-execution-blocked-by-powershell-execution-policy)
  - [`Source ISO is not capable of automated installation (missing /auto-installer-capable)`](#source-iso-is-not-capable-of-automated-installation-missing-auto-installer-capable)
  - [Double-checking with 7-Zip](#double-checking-with-7-zip)
- [Comparison with Official `proxmox-auto-install-assistant`](#comparison-with-official-proxmox-auto-install-assistant)
- [Security & Testing Notes](#security--testing-notes)
- [Acknowledgements & License](#acknowledgements--license)

---

## Features

- **Zero external dependencies:** Uses only built-in .NET `FileStream`, `BitConverter`, and `Encoding` APIs.
- **No bootloader patching required:** Leaves `/boot/grub/grub.cfg`, El Torito BIOS/UEFI boot images, and the original ISO volume UUID intact.
- **ISO9660 + Rock Ridge + Joliet aware:** Properly parses SUSP/RRIP (`SP`, `NM`, `PX`, `CE`, `ST`) and optional Joliet descriptors, builds sorted directory records, and relocates the root directory (updating Path Tables and immediate subdirectory `..` links) when needed.
- **Hybrid MBR / GPT preservation:** Extends pure MBR hybrid ISO partitions or relocates backup GPT headers and partition entry arrays with recalculated IEEE 802.3 CRC32 checksums.
- **Automatic encoding normalization:** Writes `/auto-installer-mode.toml` and `/answer.toml` as **UTF-8 without BOM** with Unix **LF** line endings.
- **Built-in self-verification:** Reads every injected file back from the patched ISO byte-for-byte before finalizing the output file.
- **Inspect & validate helpers:** Includes `inspect-iso` (with sensitive field redaction by default) and basic `validate-answer` checks.
- **ISO-embed only by design:** Intentionally avoids separate `proxmox-ais` USB partition layouts and HTTP fetch servers — the resulting ISO is completely self-contained.

---

## Requirements

- **Windows PowerShell 5.1** (built into Windows 10/11 and Windows Server) or **PowerShell 7+**
- An automated-install-capable Proxmox installer ISO (must contain `/auto-installer-capable`)
- Free disk space for a temporary working copy plus the final output ISO (roughly 2× the source ISO size)

No administrator privileges are needed to prepare or inspect an ISO file.

---

## Quick Start

1. **Download or clone the repository:**

   ```powershell
   git clone https://github.com/Flous235/proxmox-autoinstall-win.git
   cd proxmox-autoinstall-win
   ```

2. **(Optional) Run basic checks on your `answer.toml`:**

   ```powershell
   .\Proxmox-AutoInstallAssistant.ps1 validate-answer -InputPath "C:\Downloads\answer.toml"
   ```

3. **Embed `answer.toml` into your Proxmox ISO:**

   ```powershell
   .\Proxmox-AutoInstallAssistant.ps1 prepare-iso -InputPath "C:\Downloads\proxmox-ve.iso" -AnswerFile "C:\Downloads\answer.toml"
   ```

   By default, this creates `proxmox-ve-auto-from-iso.iso` in the same folder as the input ISO.

4. **Inspect the generated ISO before flashing:**

   ```powershell
   .\Proxmox-AutoInstallAssistant.ps1 inspect-iso -InputPath "C:\Downloads\proxmox-ve-auto-from-iso.iso"
   ```

   Pass `-ShowSensitive` if you want to display passwords or tokens verbatim instead of `<redacted>`.

---

## Commands & Parameters

### `prepare-iso`

Embeds `/auto-installer-mode.toml` (`mode = "iso"`), `/answer.toml`, and an optional `/proxmox-first-boot` executable into a copy of the source ISO.

```powershell
.\Proxmox-AutoInstallAssistant.ps1 prepare-iso -InputPath <iso> -AnswerFile <answer.toml> [options]
```

| Parameter | Alias | Required | Description |
| :--- | :--- | :---: | :--- |
| `-InputPath <path>` | `-Input`, `-i` | Yes | Source Proxmox ISO (must contain `/auto-installer-capable`). |
| `-AnswerFile <path>` | — | Yes | Path to `answer.toml` to embed at `/answer.toml`. |
| `-OutputPath <path>` | — | No | Target ISO path. Defaults to `<name>-auto-from-iso.iso` next to the input ISO. |
| `-OnFirstBoot <path>` | — | No | Executable run on first boot after install (max **1 MiB**, stored as `/proxmox-first-boot` with POSIX mode `0755`). Must also be enabled in `answer.toml`. |
| `-VlanId <2..4094>` | — | No | Installer/management VLAN tag (`vlan_id` in `/auto-installer-mode.toml`). Requires a Proxmox ISO that supports it. |
| `-TmpDir <dir>` | — | No | Staging directory for the temporary ISO copy. Defaults to the source ISO's directory. |

**With optional parameters:**

```powershell
.\Proxmox-AutoInstallAssistant.ps1 prepare-iso -InputPath "C:\Downloads\proxmox-ve.iso" -AnswerFile "C:\Downloads\answer.toml" -OutputPath "C:\Output\pve-node01-auto.iso" -OnFirstBoot "C:\Scripts\first-boot.sh" -VlanId 10
```

> **Note:** You can also run `prepare-iso` against an ISO that was previously prepared with another mode (e.g., `partition` or `http`). Existing `/auto-installer-mode.toml` and `/answer.toml` root entries are replaced cleanly with the new embedded configuration.

---

### `inspect-iso`

Reads `/.disk/info`, checks `/auto-installer-capable`, parses `/auto-installer-mode.toml`, and prints the embedded `/answer.toml` (with sensitive fields redacted by default).

```powershell
.\Proxmox-AutoInstallAssistant.ps1 inspect-iso -InputPath <iso> [-ShowSensitive]
```

| Parameter | Alias | Required | Description |
| :--- | :--- | :---: | :--- |
| `-InputPath <path>` | `-Input`, `-i` | Yes | ISO file to inspect. |
| `-ShowSensitive` | — | No | Show `root-password`, `root-password-hashed`, `subscription-key`, and webhook `auth-token` verbatim instead of `<redacted>`. |

Redacted sections and keys (both canonical `kebab-case` and legacy `snake_case` names are masked):
- `[global]`: `root-password`, `root-password-hashed`, `subscription-key`
- `[post-installation-webhook]`: `auth-token`

---

### `validate-answer`

Performs lightweight client-side checks on an `answer.toml` file (does not replace full Rust schema validation).

```powershell
.\Proxmox-AutoInstallAssistant.ps1 validate-answer -InputPath <answer.toml>
```

Checks performed:
- File exists and is non-empty
- Warns if a UTF-8 BOM is present (automatically stripped by `prepare-iso`)
- Warns on deprecated `snake_case` keys outside `[network.filter]`, `[network.bond.filter]`, and `[disk-setup.filter]` (kebab-case is preferred since PVE 8.4-1 / PBS 3.4-1)
- Verifies `[global]`, `[network]`, and `[disk-setup]` sections exist
- Verifies `global.fqdn` contains a dot (`.`)

---

### `help`

Displays built-in usage documentation:

```powershell
.\Proxmox-AutoInstallAssistant.ps1 help
```

---

## Writing the Prepared ISO to a USB Drive

Write the generated `*-auto-from-iso.iso` as a **raw / DD image** using tools such as **Rufus (DD Image mode)** or **balenaEtcher**.

> **Do not modify the USB partitions:** A written Proxmox hybrid ISO creates several partitions (e.g., small raw metadata partitions, an ~8 MB EFI partition, and the main installer image) that Windows Disk Management cannot fully browse. Do **not** format, delete, or copy `answer.toml` onto those partitions — everything is already embedded inside the ISO.

---

## How It Works

Unlike legacy remastering guides, modern Proxmox installer ISOs do **not** require editing `/boot/grub/grub.cfg` to activate unattended installation. The official `proxmox-auto-install-assistant` relies on `xorriso` to inject `/auto-installer-mode.toml` (and optional `/answer.toml` and `/proxmox-first-boot`) into the ISO root directory; the bundled GRUB configuration automatically detects those files at boot.

This script reproduces that exact ISO layout in pure PowerShell:

1. Copies the source ISO to a temporary `.tmp` file in `-TmpDir` (or alongside the source ISO).
2. Parses the Primary Volume Descriptor (PVD), optional Joliet Supplementary Volume Descriptor (SVD), and Rock Ridge metadata, verifying `/auto-installer-capable` is present.
3. Appends new file extents aligned to **2048-byte** ISO9660 sectors at the end of the image:
   - `/auto-installer-mode.toml`:
     ```toml
     mode = "iso"
     partition_label = "proxmox-ais"

     [http]
     ```
     *(Includes `vlan_id` before `[http]` if `-VlanId` is set, preserving exact compatibility with `AutoInstSettings` deserialization in `proxmox-auto-installer`.)*
   - `/answer.toml` (UTF-8 without BOM, LF line endings)
   - `/proxmox-first-boot` (optional, POSIX mode `0755`)
4. Rebuilds the root directory sorted per ECMA-119 with matching Rock Ridge (`PX` + `NM`) and Joliet (UTF-16BE) records. If the new directory fits in the original allocation it is updated in-place; otherwise it is appended at the end and `.`, `..`, Type-L/M Path Tables, and immediate subdirectory `..` pointers are updated.
5. Updates `Volume Space Size` in the PVD/SVD and adapts the hybrid system area (extends pure MBR ISO partition entries, or relocates the backup GPT header/entry array with recalculated CRC32 checksums and protective MBR size).
6. Re-reads every injected file from the modified ISO and compares it byte-for-byte before copying the final ISO to `-OutputPath`.

---

## Troubleshooting

### Installer fails with `no filter defined`
Usually caused by one of the following in `answer.toml`:
- `[disk-setup.filter]` is present but empty or contains only commented (`#`) lines, and no `disk-list` is specified.
- `[network.filter]` is present but empty (or `source = "from-answer"` lacks an active filter).
- Options such as `filesystem` or `filter-match` were accidentally placed *below* `[disk-setup.filter]`, turning them into filter keys.

Fix the section structure, re-run `prepare-iso`, and verify with `inspect-iso`.

### Finding exact `udev` disk/NIC properties
Because hardware matching runs against Linux `udev` attributes, boot the target server into the Proxmox installer's **Debug Mode** shell and run:

```bash
proxmox-auto-install-assistant device-info
```

You can also test filters directly on that host before embedding them:

```bash
proxmox-auto-install-assistant device-match --filter-match all disk 'ID_SERIAL_SHORT=*2222*' 'DEVNAME=*nvme*'
```

### Script execution blocked by PowerShell Execution Policy
Run the script with a one-time process bypass:

```powershell
powershell -ExecutionPolicy Bypass -File .\Proxmox-AutoInstallAssistant.ps1 prepare-iso -InputPath "C:\Downloads\proxmox-ve.iso" -AnswerFile "C:\Downloads\answer.toml"
```

### `Source ISO is not capable of automated installation (missing /auto-installer-capable)`
The ISO is too old or is not a Proxmox automated-install-capable ISO. Download a newer Proxmox VE / PBS / PDM installer image.

### Double-checking with 7-Zip
If you have 7-Zip installed, open the generated `*-auto-from-iso.iso` and confirm `auto-installer-mode.toml` and `answer.toml` appear directly in the root directory.

---

## Comparison with Official `proxmox-auto-install-assistant`

| Feature | Official Linux Binary | `Proxmox-AutoInstallAssistant.ps1` |
| :--- | :---: | :---: |
| Runs natively on Windows (no WSL/Docker/xorriso) | No | **Yes** |
| `prepare-iso` (embed `answer.toml` in ISO) | Yes | **Yes** |
| `prepare-iso` (`partition` / `http` modes) | Yes | No (removed by design) |
| `--on-first-boot` (`/proxmox-first-boot`) | Yes | **Yes** |
| `--vlan-id` | Yes | **Yes** |
| `inspect-iso` (with redaction / `-ShowSensitive`) | Yes | **Yes** |
| `validate-answer` (basic keys/sections/BOM/FQDN) | Yes (full schema + locale) | Basic checks only |
| `--verify-root-password` | Yes | No (Linux `crypt`) |
| `--pxe` / `--pxe-loader ipxe` | Yes | No (requires `zstd` → `gzip`) |
| `device-info`, `device-match`, `system-info` | Yes | No (Linux `sysfs`/`udevadm`) |

> **ISO format note:** Multi-extent ISO9660 files are not supported by the built-in ISO parser (standard Proxmox installer ISOs do not use them for the injected root files).
