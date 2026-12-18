# Proxmox VE Auto-Install USB Creator for Windows

A user-friendly PowerShell script to create **unattended (headless) Proxmox VE bootable USB installers** directly from Windows — no monitor, keyboard, or mouse needed on the target server, and no Linux tools required.

`Create-ProxmoxAutoUSB.ps1` writes an official Proxmox VE ISO raw to a USB flash drive, creates a FAT32 `proxmox-ais` partition in the remaining space, and copies your `answer.toml` configuration onto it automatically.

---

## Features

- **Pure Windows solution:** Runs natively with built-in Windows PowerShell 5.1 — no third-party flashing tools or extra setup required.
- **Auto-elevation:** Requests Administrator privileges automatically if not already running elevated.
- **GUI file pickers:** Choose your Proxmox VE ISO and `answer.toml` via standard Windows Open File dialogs (optional CLI parameters are also supported).
- **Safety filters:** Lists only removable USB drives (boot and system drives are hidden), verifies available capacity (`ISO size + 32 MB`), and requires typing `YES` in uppercase before erasing any disk.
- **4 KB aligned raw write:** Writes the ISO block-by-block directly to `\\.\PhysicalDrive<N>` using a 4 MB buffer with 4096-byte final block alignment (safe for 512e and 4Kn drives) and shows live progress.
- **Large USB stick support:** Caps the `proxmox-ais` FAT32 partition at **1 GB** so formatting succeeds reliably under Windows even on 64 GB, 128 GB, or larger flash drives.
- **Encoding & filename cleanup:** Automatically normalizes `answer.toml` to clean **UTF-8 without BOM** with Unix (`LF`) line endings and always saves it as `answer.toml` (even if a `.txt` file was picked accidentally, with a warning).
- **Graceful fallback:** If Windows cannot create a second partition on a hybrid ISO layout, the script completes cleanly and prints clear instructions for placing `answer.toml` on a second small FAT32 USB drive labeled `proxmox-ais`.

---

## Requirements

- **OS:** Windows 10 or Windows 11 with **Windows PowerShell 5.1** (built in)
- **ISO:** Official **Proxmox VE ISO** (version 8.2 or newer, e.g. `proxmox-ve_9.3-1.iso`) from [proxmox.com/en/downloads](https://www.proxmox.com/en/downloads)
- **Answer file:** A valid `answer.toml` configuration file (see examples below)
- **Hardware:** A USB flash drive (4 GB or larger recommended)

---

## Repository Structure

```text
.
├── Create-ProxmoxAutoUSB.ps1   # Creates the bootable USB stick + 'proxmox-ais' partition
├── answer.toml.example         # Optional template
└── README.md
```

---

## Installation

### Option 1: Clone with Git
```powershell
git clone [https://github.com/Flous235/proxmox-autoinstall-usb-windows.git](https://github.com/Flous235/proxmox-autoinstall-usb-windows.git)
cd proxmox-autoinstall-usb-windows
```

### Option 2: Download without Git
1. Open [github.com/Flous235/proxmox-autoinstall-usb-windows](https://github.com/Flous235/proxmox-autoinstall-usb-windows).
2. Click the green **Code** button and select **Download ZIP**.
3. Extract the archive to a local folder of your choice (e.g. `C:\Tools\proxmox-autoinstall-usb-windows`).

*(No further installation is needed — the script runs directly with built-in Windows PowerShell 5.1.)*


---

## Step 1: Create Your `answer.toml`

Create a text file named `answer.toml` with your desired server settings.

### Option A: DHCP (Simplest)
The server automatically obtains an IP address from your router (check your router's DHCP leases after installation).

```toml
[global]
keyboard = "en-us"
country = "us"
fqdn = "pve.home.arpa"
mailto = "admin@example.com"
timezone = "UTC"
root_password = "ChangeThisStrongPassword!"

[network]
source = "from-dhcp"

[disk-setup]
filesystem = "ext4"
disk_list = ["/dev/sda"]
```

### Option B: Static IP Address
Replace the `[network]` section above with:

```toml
[network]
source = "from-answer"
cidr = "192.168.1.50/24"
gateway = "192.168.1.1"
dns = "192.168.1.1"
```

### Key Fields to Double-Check
- **`fqdn`:** Must be a fully qualified domain name containing a dot (e.g. `pve.home.arpa`, not just `pve`).
- **`disk_list`:** Must match the target drive name in Linux (typically `["/dev/sda"]` for SATA drives or `["/dev/nvme0n1"]` for NVMe SSDs).
- **`keyboard` / `country` / `timezone`:** Adjust to match your locale (e.g. `"de"`, `"at"`, `"Europe/Vienna"`).
- **`root_password`:** Use a strong password — you will log in as `root` with this password after installation.

*(For advanced options such as ZFS RAID-1, SSH keys, or NIC/disk filters, see the official [Proxmox VE Automated Installation documentation](https://pve.proxmox.com/wiki/Automated_Installation).)*

---

## Step 2: Create the Auto-Install USB Drive

> **WARNING:** This script **completely erases** all data on the selected USB drive. Double-check the disk model and size before confirming.

### Interactive Usage (Recommended)
1. Download or clone this repository and save `Create-ProxmoxAutoUSB.ps1` in a local folder.
2. Right-click `Create-ProxmoxAutoUSB.ps1` and select **Run with PowerShell** — or run it from a PowerShell window:
   ```powershell
   powershell -ExecutionPolicy Bypass -STA -File .\Create-ProxmoxAutoUSB.ps1
   ```
3. Accept the Administrator (UAC) prompt when requested.
4. Select your **Proxmox VE ISO** in the first dialog.
5. Select your **`answer.toml`** file in the second dialog.
6. Enter the **ID** of your target removable USB drive from the list (or `Q` to cancel).
7. Review the summary and type `YES` (uppercase) to start writing.
8. Wait until you see `SUCCESS! Your Proxmox auto-install USB is ready.` and press Enter to close.

### Command-Line Parameters (Optional)
You can pass any or all arguments directly to skip the interactive prompts:

```powershell
.\Create-ProxmoxAutoUSB.ps1 `
  -IsoPath "C:\Downloads\proxmox-ve_9.3-1.iso" `
  -TomlPath "C:\Downloads\answer.toml" `
  -DiskNumber 2
```

| Parameter | Description |
| :--- | :--- |
| `-IsoPath` | Path to the source Proxmox VE `.iso` file |
| `-TomlPath` | Path to your `answer.toml` configuration file |
| `-DiskNumber` | Windows disk number of the target removable USB drive |

*(The uppercase `YES` confirmation prompt is still required even when passing parameters.)*

---

## Step 3: Deploy on Your Server

1. Plug the prepared USB drive and an **Ethernet cable** into your server.
2. Make sure the server is configured to boot from USB.
3. Power on the server and wait roughly **5–10 minutes** while Proxmox installs and reboots automatically.
4. **Remove the USB drive** after reboot so it does not trigger another reinstall on future restarts.
5. Open the Proxmox web UI in your browser:
   ```text
   https://<SERVER-IP>:8006
   ```
6. Accept the self-signed TLS certificate warning and sign in with:
   - **Username:** `root`
   - **Password:** the `root_password` defined in your `answer.toml`

---

## Troubleshooting & Notes

- **Windows cannot create the `proxmox-ais` partition after writing the ISO:**
  Some USB flash drives or Windows builds block partitioning on hybrid ISO layouts. If the script shows a warning at Step 3, the Proxmox ISO itself was still written successfully. Format a **second small USB drive** as **FAT32**, label it exactly `proxmox-ais`, copy `answer.toml` into its root directory, and plug both USB drives into the server during boot.
- **Server boots into the manual installer instead of auto-installing:**
  Verify that the partition label is exactly `proxmox-ais` and the file is named `answer.toml` (not `answer.toml.txt`). Carefully check all fields in `answer.toml` — common mistakes include a missing dot in `fqdn`, an empty or invalid value, or the wrong device path in `disk_list` (e.g. `/dev/sda` vs. `/dev/nvme0n1`).
- **PowerShell Execution Policy blocks the script:**
  Launch it with `-ExecutionPolicy Bypass` (as shown in Step 2). This applies only to that single run and does not change your system-wide policy.
- **Installation finishes, but the web UI is unreachable:**
  Confirm that the Ethernet cable is connected to the active NIC. If using `source = "from-dhcp"`, check your router's DHCP lease table for the assigned IP. If using a static IP, verify there is no IP conflict and that the subnet mask and gateway match your network.
- **PowerShell version note:**
  When auto-elevating, the script launches `powershell.exe` (Windows PowerShell 5.1, built into Windows 10/11).

---

## Disclaimer

`Create-ProxmoxAutoUSB.ps1` performs raw writes directly to physical disk devices (`\\.\PhysicalDrive<N>`). Although built-in safeguards limit selection to removable USB drives and require explicit `YES` confirmation, always verify your target disk ID before proceeding.

## License

Add your preferred license here (for example, [MIT License](https://choosealicense.com/licenses/mit/)).
](https://github.com/Flous235/proxmox-autoinstall-usb-windows.git)
