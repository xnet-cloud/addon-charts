#!/bin/sh
# cloud-init 已将本节点的参数写到系统盘。
set -eu
cd "$(dirname "$0")"
test -s /etc/vm-cluster/cluster.env
install -m 0644 bootstrap.py /etc/vm-cluster/bootstrap.py
install -m 0644 vm-cluster.service /etc/systemd/system/vm-cluster.service
systemctl daemon-reload
systemctl enable --now --no-block vm-cluster.service
