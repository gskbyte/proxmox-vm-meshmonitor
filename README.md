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

## Add a USB Bluetooth Dongle Later

The VM pre-installs `bluez`, common USB Bluetooth firmware packages, and [`meshtastic-ble-bridge`](https://github.com/Yeraze/meshtastic-ble-bridge) in `/opt/meshtastic-ble-bridge`.
The `meshtastic-ble-bridge.service` unit stays disabled until you configure a device MAC address.
The script does not pass through USB hardware automatically.

After you create the VM, do these steps to connect a BLE Meshtastic node:

1. Connect the USB Bluetooth dongle to the Proxmox VE host.
2. In the Proxmox VE web UI, select the MeshMonitor VM.
3. Open **Hardware** > **Add** > **USB Device**.
4. Select **Use USB Vendor/Device ID** and choose your Bluetooth dongle.
5. Reboot the VM.
6. Confirm that the VM detects the adapter with `bluetoothctl list`.
7. Scan for your Meshtastic node:

```bash
meshtastic-ble-bridge --scan
```

8. Pair and trust the node in `bluetoothctl`:

```bash
bluetoothctl
pair AA:BB:CC:DD:EE:FF
trust AA:BB:CC:DD:EE:FF
exit
```

9. Put the node MAC address in `/etc/meshmonitor/ble-bridge.env` (`BLE_ADDRESS=AA:BB:CC:DD:EE:FF`).
10. Enable and start the BLE bridge service:

```bash
systemctl enable --now meshtastic-ble-bridge
```

11. In the MeshMonitor web UI, add `127.0.0.1` on port `4403` as a source.

To monitor bridge logs, run `journalctl -u meshtastic-ble-bridge -f`.
