# 开发与复用

在目录根部操作。单台 VM 的已验证模板是 `04-vm.yaml`。保留根目录为基准，使用独立补丁创建变体。可先运行 `kubectl kustomize .` 查看日常资源的完整 YAML。

## 环境参数与引用关系

| 参数 | 当前示例 | 一起调整的位置 |
|---|---|---|
| 节点、物理接口、VLAN | master1、eno1、0 | `../network-setup/01-provider-network.yaml`、`../network-setup/02-vlan.yaml` 的节点选择器、defaultInterface、id |
| 外部网络 | vfip-lan、vfip-lan-vlan | `../network-setup/01-provider-network.yaml`、`../network-setup/02-vlan.yaml`、`../network-setup/03-external-subnet.yaml`、`setup/00-router-eip.yaml`、`setup/01-vpc.yaml`、`03-eip.yaml` |
| 外部地址池 | 192.168.20.0/22 | 同步调整外部子网、excludeIps 和 VM 的 LAN 回程路由 |
| 外网网关 | 192.168.23.1 | 外部子网的 gateway、VPC 的 nextHopIP |
| VPC、路由端口 | vfip-lan-vpc、192.168.21.157 | VPC 名、`setup/02-network.yaml` 中私网的 vpc、lrp 名与 v4Ip、FIP 的 vpc |
| 浮动地址 | 192.168.21.156 | `03-eip.yaml` 的 v4Ip、地址池、`checks/06-probe.yaml` 的目标。FIP 使用 ovnEip 引用 EIP 名称 |
| 目标命名空间 | vm-fip-test | Namespace、VM、附加网络、探测 Pod、RoleBinding 的 subject、provider 前缀 |
| Multus 网络 | vfip-lan-net | 私网 Subnet 与 NAD 的 provider 均为 `<网络名>.<命名空间>.ovn`。同步改 VM 注解前缀和 multus.networkName |
| 黄金镜像 | default/ubuntu-k8s-golden | `04-vm.yaml` 的 source.pvc。跨命名空间克隆还需核对 主 Chart 的 `cdi.clone.globalEnabled` 或管理员提供的授权 |
| 虚拟机配置 | 1 核、2 GiB、75 GiB | domain.cpu、domain.resources.requests、dataVolumeTemplates.storage，按源盘大小和存储类调整 |
| 克隆盘名 | favorite-clone | dataVolumeTemplates 中的 name 与 volumes 中的 dataVolume.name 一致 |
| 私网 | 10.251.0.0/24、10.251.0.1 | 私网 Subnet、networkData 地址前缀和 routes 中所有 via |
| VM 私网 IP | 10.251.0.11 | VM 注解、networkData.addresses 和 `05-fip.yaml` 的 v4Ip 三处一致 |
| 网卡 MAC | podnet 末尾 10、private 末尾 11 | interfaces 与 networkData.match 对应，private 还要同步至注解 |
| 回程路由 | 192.168.20.0/22、192.168.0.0/20、10.244.0.0/16 | 按实际 LAN、管理网段及到达 VM 的 Pod 源网段调整 routes。私网 MTU 按现场 CNI 调整 |

主网卡通过 DHCP 获取默认路由。来自浮动 IP 的请求由第二张网卡接收，来宾需要经私网网关向实际客户端网段回包。Pod 流量发生源地址转换时，按转换后的源网段核对。

## 用补丁生成第二台 VM

`examples/second-vm/vm-patch.yaml` 复用主模板的镜像和计算资源，生成 `vfip-lan-vm-02`、`favorite-clone-02` 和两枚新 MAC，私网地址使用 `10.251.0.12`。示例只生成 VM，保留现有 EIP 和 FIP 归属。创建前请核对地址、MAC、名称和存储容量。

```bash
kubectl get subnet vfip-lan-private -o jsonpath='{.status.v4availableIPrange}'
kubectl -n vm-fip-test get vm,dv,pvc
kubectl patch --local -f 04-vm.yaml --type=json --patch-file examples/second-vm/vm-patch.yaml -o yaml
kubectl patch --local -f 04-vm.yaml --type=json --patch-file examples/second-vm/vm-patch.yaml -o yaml | kubectl apply --dry-run=server -f -
```

检查输出中只有一个 `VirtualMachine`，确认需要第二台机器后执行创建。

```bash
kubectl patch --local -f 04-vm.yaml --type=json --patch-file examples/second-vm/vm-patch.yaml -o yaml | kubectl create -f -
kubectl -n vm-fip-test wait --for=condition=Ready vm/vfip-lan-vm-02 --timeout=10m
kubectl -n vm-fip-test get vmi vfip-lan-vm-02 -o wide
```

结束测试并确认可以回收第二台 VM 的系统盘后，执行 `kubectl -n vm-fip-test delete vm vfip-lan-vm-02 --cascade=foreground`。这条命令只选择示例的第二台 VM。

### 让第二台 VM 同时具备独立的浮动 IP

1. 请管理员预留另一个 LAN 地址。现有两个地址已分配给第一台 VM 和 VPC 路由器。
2. 仅将新地址从外部子网的排除区间移出，保留其余地址的排除范围。确认生效。
3. 在独立目录复制 `03-eip.yaml` 与 `05-fip.yaml`。分别设置新的资源名，EIP 指定新 LAN 地址，FIP 的 ovnEip 引用新 EIP 名称，v4Ip 指向 `10.251.0.12`。
4. 先申请新 EIP，确认 READY，再绑定新的 FIP。原来的路由器端口和共享网络继续使用。

## 修改后自检

先执行 `kubectl apply --dry-run=server -k .`，再预检第二台的补丁输出。补丁中的数组下标依赖模板顺序，`test` 操作会核对目标名称。cloud-init 的 userData 和 networkData 是多行字符串，调整网络时记得同步补丁内的地址、MAC、MTU 和路由。

服务端预检只校验资源和准入规则。实际验收还需要检查克隆状态、VM 启动、FIP 目标和登录，见[测试说明](README.md#login)。
