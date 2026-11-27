#!/bin/bash
# User Data untuk NAT-Instance-1 dan NAT-Instance-2 (Amazon Linux 2023)
# Log troubleshooting: /var/log/user-data.log
exec > >(tee /var/log/user-data.log) 2>&1
set -x

dnf install -y iptables-services
systemctl enable iptables
systemctl start iptables

# Aktifkan IP Forwarding secara permanen
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/custom-ip-forwarding.conf
sysctl -p /etc/sysctl.d/custom-ip-forwarding.conf

# NAT Masquerading pada interface utama
PRIMARY_IF=$(ip route show default | awk '/default/ {print $5}' | head -n1)
iptables -t nat -A POSTROUTING -o "$PRIMARY_IF" -j MASQUERADE
iptables -F FORWARD
service iptables save
