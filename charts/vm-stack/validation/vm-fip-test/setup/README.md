# 新环境准备

在 `vm-fip-test` 根目录执行命令。已有相同共享资源时只核对状态，跳过对应创建步骤。同名资源属于其他项目时先更换名称。测试前先看[环境参数表](../DEVELOPMENT.md)。

## 1. 确认环境和命名空间

集群需要 KubeVirt、CDI、Multus 和 Kube-OVN。源 PVC 应为 Bound，默认存储类应能提供足够容量和所需的克隆能力。本例使用支持 NoCloud 网络配置的 Ubuntu 黄金镜像。

```bash
kubectl config current-context
kubectl get storageclass
kubectl -n default get pvc ubuntu-k8s-golden
kubectl get node master1 -L ovn.kubernetes.io/external-gw
kubectl get provider-networks,vlans,subnets,vpcs,ovn-eips,ovn-fips -o wide
kubectl apply -f setup/00-namespace.yaml
```

## 2. 准备 VPC 与私网

先按[公共外网说明](../../network-setup/README.md)配置或核对外网。重装、升级或重启 Kube-OVN Controller 后，务必[复查网关标签](../../network-setup/README.md#external-gw)。

**新建 VPC** 时确认 `.157` 空闲。若其他 VPC 已使用这个地址，请先释放或扩池，或按下方说明复用 VPC。

```bash
kubectl apply -f setup/00-router-eip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true ovn-eip/vfip-lan-vpc-vfip-lan --timeout=120s
kubectl get ovn-eip vfip-lan-vpc-vfip-lan -o wide
kubectl apply -f setup/01-vpc.yaml
kubectl wait --for=jsonpath='{.status.enableExternal}'=true vpc/vfip-lan-vpc --timeout=120s
kubectl wait --for=jsonpath='{.status.extraExternalSubnets[0]}'=vfip-lan vpc/vfip-lan-vpc --timeout=120s
```

**复用 VPC** 时跳过上面的命令。确认已有 VPC 已接入 `vfip-lan`，允许使用本私网，且网段无冲突。将 `setup/02-network.yaml` 的 `spec.vpc` 和固定地址示例 `05-fip.yaml` 的 `spec.vpc` 改为实际 VPC 名，检查命令也换成该名称。基于 `ipName` 的 FIP 会从 IP 对象获取私网信息。

两种方式都需要私网和 NAD。已有正确配置时只核对状态。

```bash
kubectl apply -f setup/02-network.yaml
kubectl get vpcs/vfip-lan-vpc subnets/vfip-lan-private -o wide
kubectl -n vm-fip-test get network-attachment-definition vfip-lan-net
```

等待超时请先检查网关标签和 VPC 事件，暂停创建 VM。请核对 OVN 路由端口。预期私网端口为 `10.251.0.1/24`，外部端口为 `192.168.21.157/22` 且有网关机箱。绑定 FIP 后才会有对应的 `dnat_and_snat` 规则。

```bash
kubectl -n kube-system exec deploy/ovn-central -c ovn-central -- ovn-nbctl show vfip-lan-vpc
```

## 3. 核对跨命名空间克隆权限

管理员可检查目标命名空间的 ServiceAccount 在源命名空间中的克隆权限。

```bash
kubectl -n default auth can-i create datavolumes.cdi.kubevirt.io --subresource=source --as=system:serviceaccount:vm-fip-test:default --as-group=system:serviceaccounts --as-group=system:serviceaccounts:vm-fip-test --as-group=system:authenticated
```

主 Chart 的 `cdi.clone.globalEnabled` 默认绑定 CDI 的 `cdi.kubevirt.io:clone-sourcer` 角色。结果为 `yes` 时可以继续。若为 `no`，请管理员核对该角色和授权开关。关闭全局授权时，可在黄金镜像所在命名空间单独给目标账号授权。

## 4. 选择一个示例

确认 `.157` 已分配给路由端口且 `.156` 空闲后，按[固定地址示例](../README.md#daily)或[自动分配示例](../examples/README.md)创建 EIP、VM 和 FIP。只申请所选场景的 EIP。

<a id="cleanup"></a>
## 回收示例网络

按所选示例先清理 FIP、VM、克隆盘及本例申请的 NAT EIP。确认私网内没有其他 VM 后，执行 `kubectl delete -f setup/02-network.yaml`。**仅当 VPC 由本例创建且无其他子网使用时**，再执行以下命令。保留复用的 VPC、路由器地址和公共外网。

```bash
kubectl delete -f setup/01-vpc.yaml --timeout=120s
kubectl delete -f setup/00-router-eip.yaml --ignore-not-found
```

参考 [Kube-OVN 物理网络接入](https://kubeovn.github.io/docs/v1.17.x/en/start/underlay/)、[OVN EIP 与 FIP](https://kubeovn.github.io/docs/v1.17.x/en/vpc/ovn-eip-fip-snat/) 和 [CDI 克隆授权](https://github.com/kubevirt/containerized-data-importer/blob/main/doc/RBAC.md)。
