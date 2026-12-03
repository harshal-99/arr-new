#!/bin/sh
# QTS autorun hook for the QNAP TS-433 NAS - lives on the NAS flash config
# partition and runs at boot when Control Panel -> Hardware -> "Run user
# defined processes during startup" is enabled.
# The flash partition is unmounted after boot, so copy the watchdog to tmpfs
# and run it detached from there.

# The port the NAS's address (192.168.0.18) lives on: eth0 = Adapter 1
# (2.5GbE Realtek r8125), eth1 = Adapter 2 (1GbE). See nas/PORT2-MIGRATION.md.
IFACE=eth0

cp /tmp/config/nic-watchdog.sh /tmp/nic-watchdog.sh
chmod 755 /tmp/nic-watchdog.sh
NIC_WATCHDOG_IFACE="$IFACE" setsid /tmp/nic-watchdog.sh >/dev/null 2>&1 < /dev/null &
