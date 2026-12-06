# MeshMonitor Proxmox VE VM Script

This repository contains a script that creates a Debian 13 virtual machine (VM) with [MeshMonitor](https://github.com/Yeraze/meshmonitor) on Proxmox VE.
The script follows the `community-scripts` VM structure (`vm-core.func`) and installs MeshMonitor natively with Node.js 24 and `systemd`, without Docker.

## Repository Files

- `vm/meshmonitor-vm.sh`: Creates the VM on a Proxmox VE host, or updates MeshMonitor when you run it inside the VM.
- `json/meshmonitor-vm.json`: Metadata file in the `community-scripts/DevScripts` format.

## Default VM Resources

| Setting | Default |
|---|---|
| OS | Debian 13 (Trixie) nocloud |
| Machine type | `q35` |
| CPU | 2 cores |
| RAM | 2048 MiB (plus a 2 GB swapfile inside the VM) |
| Disk | 10 GB |
| Web UI port | `3001` |

## Create the VM

Run this command as `root` in the Proxmox VE host shell:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/gskbyte/proxmox-vm-meshmonitor/main/vm/meshmonitor-vm.sh)"
```

If you have a local copy on the Proxmox VE host, run this command instead:

```bash
bash vm/meshmonitor-vm.sh
```

> **WARNING:** The Debian 13 nocloud image logs `root` in on the console without a password. Set a `root` password before you expose the VM to a network.

## First Boot

MeshMonitor installs automatically on first boot through `meshmonitor-setup.service`.
The setup uses the pre-built release runtime when a compatible archive is available (1 to 2 minutes).
If no compatible archive is available, the setup builds MeshMonitor from source (3 to 5 minutes).

To monitor setup progress inside the VM, run this command:

```bash
tail -f /var/log/meshmonitor-setup.log
```

After setup finishes, open the web UI at `http://<VM-IP>:3001`.
Sign in with the default credentials (`admin` / `changeme`) and change the password immediately.

## Update MeshMonitor

Run either command as `root` inside the VM:

```bash
meshmonitor-update
```

Or run the repository script inside the VM:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/gskbyte/proxmox-vm-meshmonitor/main/vm/meshmonitor-vm.sh)"
```

Useful updater options:

- `meshmonitor-update -s`: Show the installed version and service status.
- `meshmonitor-update -n`: Do a dry run without changes.
- `meshmonitor-update -r`: Restore the previous backup.
- `UPDATE_MODE=git meshmonitor-update`: Switch from release builds to the `main` branch.

## Add a USB Bluetooth Dongle Later

This script does not pass through or configure Bluetooth hardware.
After you create the VM, do these steps to attach a USB Bluetooth dongle:

1. Connect the USB Bluetooth dongle to the Proxmox VE host.
2. In the Proxmox VE web UI, select the MeshMonitor VM.
3. Open **Hardware** > **Add** > **USB Device**.
4. Select **Use USB Vendor/Device ID** and choose your Bluetooth dongle.
5. Reboot the VM.
6. Inside the VM, install the Linux Bluetooth stack:

```bash
apt-get update && apt-get install -y bluez
systemctl enable --now bluetooth
```

7. Confirm that the VM detects the adapter with `bluetoothctl list`.

To connect a BLE-only Meshtastic node to MeshMonitor, you can install [`meshtastic-ble-bridge`](https://github.com/Yeraze/meshtastic-ble-bridge) inside the VM and point MeshMonitor to its TCP port (`4403`).
