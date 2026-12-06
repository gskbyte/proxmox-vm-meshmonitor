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
The script waits until first-boot setup finishes and the web UI answers on port `3001`.
Setup uses the pre-built release runtime when a compatible archive is available (1 to 2 minutes).
If no compatible archive is available, setup builds MeshMonitor from source (3 to 5 minutes).

To inspect setup logs inside the VM, run this command:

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

## Bluetooth Setup (MeshCore and Meshtastic)

The VM pre-installs `bluez`, common USB Bluetooth firmware packages, native BLE-to-TCP bridges for both **MeshCore** (port `5000`) and **Meshtastic** (port `4403`), and the `meshmonitor-ble-setup` helper.
During VM creation, the script asks if you want to pass through a USB Bluetooth dongle immediately.

If you did not attach the USB Bluetooth dongle during VM creation, attach it later in Proxmox:

1. Connect the USB Bluetooth dongle to the Proxmox VE host.
2. In the Proxmox VE web UI, open **Hardware** > **Add** > **USB Device** on the MeshMonitor VM.
3. Select **Use USB Vendor/Device ID**, choose your Bluetooth dongle, and reboot the VM.

To pair a MeshCore or Meshtastic node and start its BLE bridge, run this command as `root` inside the VM:

```bash
meshmonitor-ble-setup
```

The helper scans for both MeshCore and Meshtastic BLE devices, pairs and trusts the selected node, writes its MAC address to the bridge config file, and starts the matching `systemd` service:

- **MeshCore:** `/etc/meshmonitor/meshcore-ble-bridge.env` and `meshcore-ble-bridge.service` (TCP port `5000`).
- **Meshtastic:** `/etc/meshmonitor/ble-bridge.env` and `meshtastic-ble-bridge.service` (TCP port `4403`).

After the helper finishes, open the MeshMonitor web UI and add a TCP source pointing to `127.0.0.1` on port `5000` (MeshCore) or `4403` (Meshtastic).
To inspect bridge logs, run `journalctl -u meshcore-ble-bridge -f` or `journalctl -u meshtastic-ble-bridge -f`.
