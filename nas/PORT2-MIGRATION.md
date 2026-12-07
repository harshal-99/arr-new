# Move the NAS to Adapter 2 (second LAN port)

## Why

The NAS (QNAP TS-433, 192.168.0.18) is cabled to **Adapter 1 / eth0**, a 2.5GbE
Realtek RTL8125 (`r8125` driver). On 2026-12-03 its `rx_mac_missed` counter jumped
from ~25 to ~34,000 per 15 s at the exact second the NAS became unreachable
(04:41:49). The stack was down until a router restart at 10:38. The same thing
happened twice on 12-02 and repeatedly since September. On 11-26 it also crashed
this host's kernel through the CIFS client.

**Adapter 2 / eth1** is a separate 1GbE port with a different chip and driver
(Rockchip `rk_gmac-dwmac`, Motorcomm PHY). Moving 192.168.0.18 there is both a
mitigation and a test:

- If the NAS stays reachable through the next flood (see `/var/log/arr-flood-capture/`
  and the NAS watchdog log), the Realtek port was at fault.
- If it drops off on eth1 too, the cause is upstream (router or the traffic itself).

Cost: NAS bandwidth drops from 2.5 Gb/s to 1 Gb/s, about 110 MB/s. That is close
to what the disks deliver for single streams. It mainly slows bulk copies and
several Tdarr jobs at once.

## Before you start

- Allow about 30 minutes. Expect no media access while you work.
- You'll need a second Ethernet cable and a free switch port. Adapter 2 can't
  share Adapter 1's cable.
- You'll need the QTS admin login and `sudo` on the NAS for the `harshal` SSH user.
- Check the port labels on the back of the TS-433. Adapter 1 is the **2.5GbE**
  jack and Adapter 2 is the **1GbE** jack. Today Adapter 2 reads `eth1` with
  MAC `24:5e:be:94:30:1a`, and Adapter 1 reads `eth0` with MAC `24:5e:be:94:30:19`.
- Check that `192.168.0.17` is free (no reply to `ping 192.168.0.17`). The plan
  parks Adapter 1 there for a few minutes. Pick another free address if it isn't.

## 1. Quiesce this host (on the mini PC)

This stops a live CIFS mount from reconnecting mid-write, which is the
2026-11-26 kernel-oops path.

```bash
/usr/bin/systemctl --user stop arr-mount-watchdog.timer arr-stack.service
sudo /usr/bin/systemctl stop mnt-hdd-data.automount mnt-hdd-data.mount
```

## 2. Connect Adapter 2

1. Plug the second cable from **Adapter 2** into a free port on the 2.5G switch.
   Leave Adapter 1 connected for now.
2. In QTS at `http://192.168.0.18:8080`, open **Network & Virtual Switch →
   Network → Interfaces**. Adapter 2 should show a DHCP address from the router.
   Note it as `A2_IP`.

## 3. Move the address

Do the rest in QTS at **`http://A2_IP:8080`**, not .18, so the page survives the
address change.

1. **Adapter 1 → Configure → IPv4**: set **Static 192.168.0.17**, mask
   255.255.255.0, gateway 192.168.0.1. Apply.
2. **Adapter 2 → Configure → IPv4**: set **Static 192.168.0.18**, mask
   255.255.255.0, gateway 192.168.0.1, DNS the same as Adapter 1 had. Apply.
3. **Adapter 2 → IPv6**: set **SLAAC**, as Adapter 1 had.
4. **System default gateway**: set it to **Adapter 2**. It lives under the Default
   Gateway / "Interfaces" ⋯ menu.
5. Open `http://192.168.0.18:8080`. It should load, with Adapter 2 shown as .18.
6. **Unplug Adapter 1's cable.** Then set Adapter 1 to **DHCP**, or disable it,
   so it holds no address.
7. On the router (Archer BE400), check **Advanced → Network → DHCP Server →
   Address Reservation**. If 192.168.0.18 is reserved for `24:5E:BE:94:30:19`,
   change that reservation to `24:5E:BE:94:30:1A`.

## 4. Point the NAS watchdog at eth1

In the repo on the mini PC, set `IFACE=eth1` in `nas/autorun.sh`. Then deploy
both NAS files and restart the watchdog:

```bash
cd /home/harshal/arr-new
sed -i 's/^IFACE=eth0$/IFACE=eth1/' nas/autorun.sh
# Stage in a separate folder: /tmp/nic-watchdog.sh is the copy that is running.
ssh nas 'mkdir -p /tmp/nwd-new'
scp -O nas/autorun.sh nas/nic-watchdog.sh nas:/tmp/nwd-new/
ssh -t nas 'sudo /etc/init.d/init_disk.sh mount_flash_config \
  && sudo cp /tmp/nwd-new/autorun.sh /tmp/nwd-new/nic-watchdog.sh /tmp/nasconfig_tmp/ \
  && sudo chmod 755 /tmp/nasconfig_tmp/autorun.sh /tmp/nasconfig_tmp/nic-watchdog.sh \
  && sudo /etc/init.d/init_disk.sh umount_flash_config \
  && sudo sh -c "kill \$(cat /var/run/nic-watchdog.pid); rm -f /var/run/nic-watchdog.pid; \
       cp /tmp/nwd-new/nic-watchdog.sh /tmp/nic-watchdog.run && chmod 755 /tmp/nic-watchdog.run; \
       NIC_WATCHDOG_IFACE=eth1 /bin/setsid /tmp/nic-watchdog.run </dev/null >/tmp/nwd-start.log 2>&1 & sleep 5"; sleep 2'
ssh nas 'cat /var/run/nic-watchdog.pid; tail -2 /share/CACHEDEV1_DATA/.nic-watchdog/nic-watchdog.log'
```

Keep `setsid`, the redirects and the `sleep`s: without them, the watchdog started inside
`ssh -t` + `sudo` died when the session closed (2026-12-03). Don't add `nohup`: QTS has no
`nohup` command, so `sudo sh -c "nohup ..."` fails without starting anything (2026-12-07).
If no PID appears, `/tmp/nwd-start.log` on the NAS says why.

The last line should read `started (iface=eth1 ...`, followed by `check` lines
showing both targets `ok`.

## 5. Bring the stack back (on the mini PC)

```bash
/usr/bin/ip neigh show 192.168.0.18        # expect lladdr 24:5e:be:94:30:1a
# if it still shows ...:19:  sudo /usr/bin/ip neigh flush 192.168.0.18
sudo /usr/bin/systemctl reset-failed mnt-hdd-data.mount mnt-hdd-data.automount
sudo /usr/bin/systemctl start mnt-hdd-data.automount
/usr/bin/ls /mnt/hdd/data                   # expect media and torrents
/usr/bin/systemctl --user reset-failed arr-stack.service
/usr/bin/systemctl --user start arr-stack.service arr-mount-watchdog.timer
```

## 6. Check it worked

- `docker ps` shows every container up. Jellyfin plays something.
- `tail diagnostics/ping/ping-$(date +%F).csv` shows `nas_loss` 0.
- `ssh nas ethtool eth1 | grep Speed` reads `1000Mb/s`.
- Commit the `IFACE=eth1` change in `nas/autorun.sh`.

## Afterwards: what decides it

Watch the next few days of the NAS watchdog log (`status` lines on eth1) and the
host's `journalctl --user -u arr-ping-logger`:

- **No NAS-only loss episodes, and no router restarts needed:** the Realtek
  port was the problem. Leave it on eth1.
- **The NAS still drops off:** the cause is upstream. Use the captures in
  `/var/log/arr-flood-capture/` to find the traffic.

## Roll back

Plug Adapter 1 back in, set Adapter 2 to DHCP and Adapter 1 to static
192.168.0.18 (in QTS through Adapter 2's address, then the reverse), set the
default gateway to Adapter 1, revert `IFACE=eth0`, and redeploy as in step 4.
