# VM 私网 IP 自动分配

从 `vm-fip-test` 根目录选择一个场景。两个目录各有三份可独立阅读的 YAML，使用相同的 [共享网络](../setup/README.md) 和黄金镜像，各自有独立的 VM、MAC、克隆盘、EIP 和 FIP 资源名。

| 目录 | VM 私网 IP | OvnEip | OvnFip |
|---|---|---|---|
| [根目录](../README.md#daily) | 指定 `10.251.0.11` | 指定 `.156` | 指定 `vpc` 和 `v4Ip` |
| [auto-vm-fixed-eip](auto-vm-fixed-eip/) | 自动 | 指定 `.156` | 按 `ipName` 绑定 |
| [auto-vm-auto-eip](auto-vm-auto-eip/) | 自动 | 从外网池分配 | 按 `ipName` 绑定 |

**FIP 不再占用第三个地址。** 它把 `ovnEip` 对应的外部地址映射到 `ipName` 指向的私网地址。自动分配表示从可用地址中选择，重建时可能分回同一地址。当前 `vfip-lan` 只开放了两个地址，路由器预留 `.157` 后只剩 `.156`，所以请逐个测试。要扩容，先由网管预留更多 LAN 地址并从物理 DHCP 池排除，再修改 [excludeIps](../../network-setup/03-external-subnet.yaml)。

**注意事项**　两个示例都需要 [设置并核对外网网关节点](../../network-setup/README.md#external-gw)。重装或重启控制器后，请在创建 VM 前复查 `external-gw` 标签。

## 1. 选择一个目录

新环境按[准备步骤](../setup/README.md)完成网络和克隆授权。已有环境先查看 `kubectl get ovn-eip,ovn-fip,ips`，确认路由端口已就绪。若 `.156` 已被其他场景占用，先按对应场景的清理步骤释放它。不要删除路由端口。

固定外部地址时执行以下命令。

```bash
cd examples/auto-vm-fixed-eip
```

自动分配外部地址时执行以下命令。

```bash
cd examples/auto-vm-auto-eip
```

## 2. 依次创建和检查

以下命令均在所选目录执行。如果已在准备阶段创建了本例 EIP，跳过第一行。

```bash
kubectl create -f 03-eip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true -f 03-eip.yaml --timeout=120s
kubectl get -f 03-eip.yaml -o wide
kubectl create -f 04-vm.yaml
kubectl wait --for=condition=Ready -f 04-vm.yaml --timeout=10m
kubectl get ips -o wide
```

`04-vm.yaml` 省略私网 `ip_address` 注解。Kube-OVN 为第二张网卡分配 IP，来宾通过 DHCP 获取地址，保留主网卡默认路由。迁移时同步调整私网网关和客户端回程路由。

在 `vfip-lan-private` 上找到本例 MAC 对应的 IP 对象，核对其 NAME 与 `05-fip.yaml` 的 `ipName` 一致。当前控制器启用了 `--keep-vm-ip=true`，名称为 `<VM 名>.<命名空间>.<子网 provider>`。其他环境以实际名称为准。不要用 VMI 列表里的主网卡 IP。

```bash
kubectl create -f 05-fip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true -f 05-fip.yaml --timeout=120s
kubectl get -f 05-fip.yaml -o wide
kubectl -n vm-fip-test logs -l lab=vm-fip-test -c guest-console-log --tail=-1 --prefix | grep -E 'Cloud-init .*finished|SHA256:.*ED25519'
```

确认 FIP 的 `V4IP` 等于私网 IP，`V4EIP` 等于外部地址。VM Ready 可能早于来宾 SSH 启动。等待 cloud-init 完成，在对应 VM 的控制台核对主机指纹。下面的命令读取实际 EIP，按 VM UID 区分重建后的主机身份。

```bash
ssh -o StrictHostKeyChecking=ask -o HostKeyAlgorithms=ssh-ed25519 -o HostKeyAlias="$(kubectl get -f 04-vm.yaml -o jsonpath='{.metadata.uid}')" root@"$(kubectl get -f 05-fip.yaml -o jsonpath='{.status.v4Eip}')"
```

登录后用 `hostname`、`ip -br -4 addr`、`ip route` 核对虚拟机、私网地址和回程路由。

## 3. 解绑或切换

只解绑执行第一行。重建且保留外部地址时跳过第二行，等新 VM 的 IP 对象出现后重新创建 FIP。切换场景时执行全部三行，再回到根目录。**最后一行会删除该测试 VM 和克隆盘，先备份需要的数据。**

```bash
kubectl delete -f 05-fip.yaml --ignore-not-found
kubectl delete -f 03-eip.yaml --ignore-not-found
kubectl delete -f 04-vm.yaml --cascade=foreground --wait=true --ignore-not-found
```

共享网络、路由器端口和源镜像保留。存储类若设置了 `archiveOnDelete`，NFS 端可能仍保留归档。
