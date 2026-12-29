# 公共外网接入

在 `network-setup` 目录执行。管理员为同一条 LAN 配置一次，已有可用外网时跳过创建，只核对参数和网关标签。两个示例都可单独使用这条外网。

## 1. 确认物理网络与地址池

本例由 `master1` 承载外网。请让网络管理员确认交换机端口可以接收 `192.168.20.0/22` 的二层报文，网关为 `192.168.23.1`，且 `.156`、`.157` 已在 LAN 和 DHCP 地址池中预留。管理网段 `192.168.0.0/20` 与外部网段分开配置。

## 2. 接入外部网络

**管理网卡操作可能中断 SSH。** 新接入时，先保留管理地址、路由和交换机配置，准备带外控制台与回退方案。生产环境可由管理员预先接入专用网卡。已有 `vfip-lan` 和 `vfip-lan-vlan` 时不要重复配置物理网卡。

在目标节点查看 `ip -br addr` 和 `ip route`。确认选择器只匹配预期节点，接口名与交换机配置一致。本例 `id: 0` 对应无标签接入，带标签的网络需要管理员提供 VLAN ID。

```bash
kubectl get provider-networks,vlans,subnets,vpcs,ovn-eips,ovn-fips -o wide
kubectl apply -f 01-provider-network.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true provider-networks/vfip-lan --timeout=120s
kubectl apply -f 02-vlan.yaml
kubectl apply -f 03-external-subnet.yaml
kubectl get subnets/vfip-lan -o wide
kubectl get provider-networks/vfip-lan vlans/vfip-lan-vlan -o wide
```

检查节点地址、路由、管理连接。外部子网的 `excludeIps` 含区间首尾，只放开预留的两个地址。

<a id="external-gw"></a>
## 3. 创建 VPC 前设置外网网关

首次安装、重装、升级或重启 Kube-OVN Controller 后，都要复查节点标签。已有物理网络的集群可直接从这里开始。下方的 `master1` 要替换为管理员指定、已接入目标 LAN 的节点名。多网关环境逐个核对。

```bash
kubectl -n kube-system rollout status deployment/kube-ovn-controller --timeout=120s
kubectl -n kube-system rollout status daemonset/kube-ovn-cni --timeout=120s
kubectl get node master1 -L ovn.kubernetes.io/external-gw
```

如果 `EXTERNAL-GW` 为空或为 `false`，由管理员执行以下命令。确认节点 Ready 且标签为 `true` 后再继续。

```bash
kubectl label node master1 ovn.kubernetes.io/external-gw=true --overwrite
kubectl get node master1 -L ovn.kubernetes.io/external-gw
```

`ProviderNetwork.nodeSelector` 选择接入物理网卡的节点，`Vpc.spec.enableExternal` 声明 VPC 需要外网。Kube-OVN 根据节点标签选择承担外网流量的网关。标签由管理员维护，其他 VPC 仍在使用时请保留。

## 4. 选择示例

- [单台 VM](../vm-fip-test/setup/README.md) 使用 `vfip-lan-vpc` 和 `10.251.0.0/24`。
- [双节点集群](../vm-cluster/README.md) 使用 `admin-lab-vpc` 和 `10.252.0.0/24`。

**默认地址池仅够一个外接 VPC 和一个浮动 IP。** 两个示例独立部署都预留 `.157` 给路由器，`.156` 供一台 VM 做映射。先用 `kubectl get ovn-eip,ovn-fip -o wide` 核对占用，切换时先清理前一个示例的映射、地址与专属网络。并行测试可复用同一 VPC，保留各自的私网，此时也只能对外映射一台 VM。两个独立 VPC 各带一个浮动 IP 共需四个地址，须先由管理员预留地址、修改 `03-external-subnet.yaml` 的 `excludeIps`，再给各路由端口和 NAT EIP 分配不同地址。

更换环境时同步修改网卡、节点、VLAN、外部子网及地址池。示例中的 `externalSubnet`、路由端口名 `<VPC 名>-<外部子网名>`、`extraExternalSubnets` 和默认路由的 `nextHopIP` 须与实际外网一致。

## 回收公共网络

示例清理时保留本目录资源和网关标签。仅在管理员确认所有依赖的 VPC、EIP 和业务均已移除、且有带外控制台时，按以下顺序回收本次创建的资源。复用的资源跳过。移除 ProviderNetwork 后复查管理地址和路由。

```bash
kubectl delete -f 03-external-subnet.yaml
kubectl delete -f 02-vlan.yaml
kubectl delete -f 01-provider-network.yaml
```
