#!/bin/bash
# Network between the processor and the outside, on the board: sudo ./net.sh
# Makes the interface rv0 (10.0.0.1) and lets 10.0.0.x out through the board's own network. Until the next restart.
# Then: sudo ./rv64host boot --net rv0, and in the processor's Linux:
#   ifconfig eth0 10.0.0.2 up; route add default gw 10.0.0.1; echo nameserver 1.1.1.1 > /etc/resolv.conf
set -euo pipefail
ip link show rv0 > /dev/null 2>&1 || ip tuntap add dev rv0 mode tap
ip addr replace 10.0.0.1/24 dev rv0
ip link set rv0 up
sysctl -q -w net.ipv4.ip_forward=1
iptables -t nat -C POSTROUTING -s 10.0.0.0/24 ! -o rv0 -j MASQUERADE 2> /dev/null ||
    iptables -t nat -A POSTROUTING -s 10.0.0.0/24 ! -o rv0 -j MASQUERADE
echo "rv0: 10.0.0.1"
