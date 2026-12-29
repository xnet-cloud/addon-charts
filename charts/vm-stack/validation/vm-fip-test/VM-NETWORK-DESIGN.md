# 把 VM 私网接入与浮动 IP 封装成平台功能

本文是产品和后端设计建议。以当前 [测试清单](README.md) 为参照。网络原理见 [Kube-OVN 指南](KUBE-OVN-GUIDE.md)，字段替换见 [开发说明](DEVELOPMENT.md)。以下界面和平台数据结构属于拟议设计，尚未实现。

## 1. 第一版做什么

建议先支持 **导入一条已就绪的网络，授权给项目，创建 VM 时可选绑定一个 EIP**。这样在已有集群上线时无需改节点网卡。网络管理员也可以按 [环境准备](setup/README.md) 在新集群先搭好网络。

| 平台入口 | 谁操作 | 输入 | 完成后得到什么 |
|---|---|---|---|
| 基础设施 → 网络接入 | 集群管理员 | 集群、显示名称、私网、NAD、外部子网、批准的地址及回程策略 | 一条记录，引用已有共享资源 |
| 项目 → 可用网络 | 平台管理员 | 目标命名空间、可见网络、是否允许浮动 IP、配额、删除策略 | 租户可选的网络清单和权限 |
| 虚拟机 → 创建 | 项目用户 | 镜像、规格、网盘、网络、可选私网 IP、是否绑定浮动 IP | VM、私网地址、按需生成的映射 |
| 浮动 IP → 绑定或解绑 | 有权限的项目用户 | 本项目 VM 的具体网卡和可用 EIP | 映射状态。解绑允许保留 EIP 与系统盘 |

第一版可以用平台数据库保存网络引用和项目授权，用 Kubernetes 客户端维护已有 CRD。Kube-OVN 继续负责落地路由和 NAT，KubeVirt 与 CDI 负责 VM 和克隆。先做表单、校验、预览和状态同步，新建物理网络可作为独立的管理员功能。集群级资源不能随租户 VM 的删除一起回收。

## 2. 已有集群的管理员表单

### 2.1 先选私网，其他信息按引用反查

```text
选集群 → 选私网 Subnet
          ├─ spec.vpc → Vpc → 查询已接入的外部子网和路由
          ├─ spec.provider → 反查 NAD → 验证命名空间是否允许使用
          └─ cidrBlock、gateway → 从私网读取地址、前缀、下一跳

选外部 Subnet → spec.vlan → Vlan.spec.provider → ProviderNetwork
          ├─ 读取节点选择器和实际接口，作为只读信息
          ├─ type=lrp → 确认该 VPC 的外部端口
          └─ type=nat → 对照 OvnFip 和其他 NAT 占用，列出可用地址
```

| 表单项 | 示例 | 控件与数据来源 |
|---|---|---|
| 集群、显示名称 | 已接入的集群、办公网 | 集群来自平台登记表，名称由管理员填写。按集群 ID 限定所有查询 |
| 私网 | `vfip-lan-private` | 从 Subnet 下拉选择。当前模式筛选带附加网络 provider 且属于目标 VPC 的对象 |
| VPC、私网 CIDR、网关 | `vfip-lan-vpc`、`10.251.0.0/24`、`10.251.0.1` | 从私网自动带出，禁止随意覆盖 |
| 附加网络 NAD | `vm-fip-test/vfip-lan-net` | 解析 NAD 的 `spec.config` JSON，核对插件与 provider。匹配多个时要求选择，找不到时不自动猜名称 |
| 外部子网 | `vfip-lan` | 从目标 VPC 的默认外网、额外外网中筛选。存在多个出口时要求选择，并验证实际路由和网关 |
| 出口信息 | `master1 / eno1 / VLAN 0` | 从 ProviderNetwork、Vlan、节点和实际网桥反查。只读展示，不给普通用户编辑 |
| LAN 地址来源 | 管理员预留池或已创建的 EIP | 网管提供允许使用的地址集合。与 Subnet 排除范围、现有分配、平台预留取交集并剔除占用。不可默认整个网段都可用 |
| 需要访问 VM 的客户端网段 | LAN、管理网、按需 Pod 网段 | 管理员确认实际源网段。平台生成经私网网关的来宾路由。多出口时要求明确选择回程 |
| 私网 MTU | `1400` | 根据目标 CNI、封装、节点及路径测试给出建议值。要允许管理员调整 |
| 允许项目、配额、回收策略 | `vm-fip-test`、最多 1 个 EIP、解绑后保留 | 管理员选择。还要校验真实库存，配额不能代替可用地址 |

**现有环境的容量示例**　`192.168.21.157` 是路由器端口，`192.168.21.156` 已绑定 `10.251.0.11`。按当前清单对外开放的地址，新增浮动 IP 的可分配数量是 **0**。即使第二个项目配额为 10，也应提示“仅可创建私网 VM，需扩充 LAN 地址池”。不要自动挪用另一个项目的地址。

### 2.2 管理员从哪里查

以下只读命令适合实施时人工核验。平台可用 Kubernetes API 的 list/get/watch 获取结构化数据，不用解析命令行表格。

```bash
kubectl config current-context
kubectl api-resources --api-group=kubeovn.io
kubectl get provider-networks,vlans,vpcs,subnets,ovn-eips,ovn-fips -o wide
kubectl get subnet vfip-lan-private -o yaml
kubectl get vpc vfip-lan-vpc -o yaml
kubectl get subnet vfip-lan -o yaml
kubectl get vlan vfip-lan-vlan -o yaml
kubectl get provider-network vfip-lan -o yaml
kubectl get network-attachment-definitions.k8s.cni.cncf.io -A
kubectl -n vm-fip-test get network-attachment-definition vfip-lan-net -o yaml
kubectl get nodes -o wide -L ovn.kubernetes.io/external-gw
kubectl -n vm-fip-test get vm,vmi,dv,pvc
kubectl get storageclass
kubectl -n default get pvc ubuntu-k8s-golden
```

后端至少读取对象的 `metadata.uid`、`metadata.resourceVersion`、`spec` 和可用的 `status`。配置页显示期望配置、就绪状态、上次同步时间。同步时同名对象 UID 改变要重新校验引用。API 无权限时显示“无权读取”，不要显示空库存或自动新建。

## 3. 新集群才需要的物理网络信息

| 必须确认的事实 | 如何获取 | 用于哪里 |
|---|---|---|
| 哪些节点接外网、网卡名称、网卡是否承载管理流量 | 用 `kubectl get nodes --show-labels` 核对候选节点。网管在节点执行 `ip -br link`、`ip -br addr`、`ip route`、`ip -d link show`，已有 OVS 时检查 `ovs-vsctl show` | [ProviderNetwork](../network-setup/01-provider-network.yaml) 的节点选择器、defaultInterface，必要时按版本配置不同接口 |
| 服务器收到的帧是否带 VLAN 标签 | 交换机端口配置、网络管理员的 VLAN 交付单。查清 access、trunk、native VLAN、bond 和现有 VLAN 子接口 | Vlan.spec.id。本例无标签用 0。不能从 IP 推算 VLAN ID |
| 外部 CIDR、真实网关、网关可达性 | 网管、路由器接口和 IP 地址管理系统（IPAM）。已有 Subnet 可以参考。节点默认路由可能属于管理网 | [外部子网](../network-setup/03-external-subnet.yaml)、[VPC 静态路由](setup/01-vpc.yaml) |
| 哪些 IP 归平台独占，谁维护 DHCP 排除 | 网管审批、DHCP 租约和保留记录、IPAM、其他集群占用记录 | 计算 excludeIps 和可用池，区分路由器端口与 VM 的 EIP。ping 不通无法证明地址空闲 |
| 外部网关角色、允许的额外 MAC 和 IP | 查网关配置和节点标签，确认上游交换机端口安全、云平台防伪、ARP 和路由限制 | 判断集中式 FIP 能否使用。只有三层可达时需要管理员另行提供二层接入或受支持的路由出口 |
| 私网 CIDR、客户端源地址、Pod 与 Service 网段 | 目标网络规划、主 CNI 地址池、集群网络配置。客户端 `ip route get 192.168.21.156` 查看选路源，来宾核对实际到达的源 | 私网、回程路由及重叠检测。不能仅靠 Node.spec.podCIDR 或当前 Pod 样本推断完整范围 |
| 是否允许跨项目共享网络 | 项目安全要求、Multus 实际配置、准入策略和网络策略 | 决定 NAD 的部署位置、可引用主体和是否需要独立 VPC |

**无法从 Kubernetes 可靠推断的三项**是交换机端口的实际交付方式、集群外地址的独占权，以及上游是否允许转发这些地址。平台应显示“待管理员确认”，并记录依据。生产环境把管理口接入 OVS 前要有带外控制台和回退方案，创建 VM 的请求不能触发改桥。

当整套网络由平台新建时，按命名空间及权限、物理网络、外部子网、路由器端口和预留 EIP、VPC 与私网、NAD、VM、FIP 的依赖顺序执行。已有资源使用引用模式，跳过受管理员维护的步骤。参阅 [Kube-OVN 物理接入](https://kubeovn.github.io/docs/v1.17.x/en/start/underlay/) 和 [OVN EIP/FIP](https://kubeovn.github.io/docs/v1.17.x/en/vpc/ovn-eip-fip-snat/)。

## 4. 跨命名空间的设计

建议分开保存 **VM 所属命名空间** 和 **NAD 所属命名空间**。表单只显示已经授权且可接入的网络。

| 部署方式 | 适用情况 | 实现 |
|---|---|---|
| 共用一张已有 NAD | 同一信任域，项目获准使用同一私网 | 记录 NAD 的真实 namespace 和 name。跨命名空间时使用 `<namespace>/<name>`。检查 Multus 的 namespaceIsolation、global-namespaces 及准入规则 |
| 项目内独立网络 | 多租户需要独立规划或禁止跨命名空间引用 | 为项目建立本地 NAD，关联对应私网和 provider，按隔离要求配置独立 VPC、路由和策略。不能只复制原 NAD 并保留旧 provider |
| 仅使用现有网络 | 平台没有基础网络管理权限 | 由管理员准备资源并授予访问。平台只做发现、关联和必要的实例级操作 |

例如 VM 在 `project-a`，复用 `vm-fip-test` 的 NAD，只有在允许跨命名空间时，VM 才可这样引用。

```yaml
multus:
  networkName: vm-fip-test/vfip-lan-net
```

对应 provider 仍是 `vfip-lan-net.vm-fip-test.ovn`。VM 注解键仍使用 `vfip-lan-net.vm-fip-test.ovn.kubernetes.io/ip_address` 和同前缀的 `mac_address`。新 VM 的 IP、MAC 和克隆盘名必须独立。源镜像克隆授权需覆盖实际目标账号，例如 `system:serviceaccount:project-a:default`。实际授权以集群控制器和用户身份为准。

**不要在创建项目时直接把当前 NAD 移到另一命名空间。** 这会改变 provider 标识，影响现有子网和 VM 的引用。新环境可规划专门的共享网络命名空间。即使跨命名空间引用被允许，仍应验证是否允许项目共享同一二层网络。后台授权要配合 Kubernetes RBAC、准入和实际数据面隔离，防止用户绕过界面提交任意 NAD 或其他项目的地址。

参考 [KubeVirt 网络定义](https://github.com/kubevirt/kubevirt/blob/main/staging/src/kubevirt.io/api/core/v1/schema.go)、[Kube-OVN 多网卡](https://kubeovn.github.io/docs/v1.17.x/en/advance/multi-nic/)、[Multus 命名空间隔离](https://github.com/k8snetworkplumbingwg/multus-cni/blob/master/docs/configuration.md#namespace-isolation) 和 [CDI 克隆授权](https://github.com/kubevirt/containerized-data-importer/blob/main/doc/RBAC.md)。

## 5. 平台内部数据示例

下面是方便前后端讨论的 **平台参数**，没有 Kubernetes 的 apiVersion 和 kind，不能直接 kubectl apply。每个引用在保存时补记集群和 UID。示例中现存的 EIP 只允许同一绑定的幂等操作。

```yaml
network:
  id: office-lan
  clusterRef: lab-cluster
  mode: import
  privateSubnetRef: vfip-lan-private
  externalSubnetRef: vfip-lan
  nadRef:
    namespace: vm-fip-test
    name: vfip-lan-net
  clientCidrs:
    - 192.168.20.0/22
    - 192.168.0.0/20
    - 10.244.0.0/16
  guestMtu: 1400
  eipPolicy:
    mode: existingOnly
    allowedRefs: [vfip-eno1-eip]
    retainOnUnbind: true

grant:
  networkRef: office-lan
  namespace: vm-fip-test
  allowFloatingIp: true
  maxFloatingIps: 1

vmRequest:
  namespace: vm-fip-test
  name: vfip-lan-vm
  imageRef: default/ubuntu-k8s-golden
  cpu: 1
  memory: 2Gi
  diskSize: 75Gi
  networkRef: office-lan
  privateIp: 10.251.0.11
  floatingIp:
    enabled: true
    eipRef: vfip-eno1-eip
```

这里的 `clientCidrs` 表示需要经私网网关返回的目的前缀，不能当作防火墙白名单。本例使用原清单中的回程策略。实际应根据源地址转换、业务网络和路由冲突调整。`existingOnly` 只绑定已批准的现有 EIP，适合作为第一版。后续扩展自动申领时，增加批准地址池、预留和释放流程。

### 5.1 从请求生成哪些字段

| 计算依据 | 最终写入位置 |
|---|---|
| 私网 Subnet.spec.vpc | [05-fip.yaml](05-fip.yaml) 的 spec.vpc，绑定前确认它确实接入选中外网 |
| NAD 的 namespace/name 与实际 provider | [04-vm.yaml](04-vm.yaml) 的 multus.networkName、两条注解前缀 |
| 已预留的私网地址与子网前缀 | VM 注解 ip_address、来宾 networkData.addresses、OvnFip.spec.v4Ip，三处同源 |
| 两枚独立 MAC | 两个虚拟网卡与 cloud-init 的匹配项。第二枚另写入 private 网络注解 |
| 私网 gateway 与 clientCidrs | 来宾的 routes，保留第一张网卡的 DHCP 默认路由 |
| 经过授权的外部子网和 LAN 地址 | 新申请时创建 [03-eip.yaml](03-eip.yaml) 对应的 nat 类型 OvnEip。导入现有 EIP 时只引用 |
| 已就绪的 OvnEip.metadata.name | OvnFip.spec.ovnEip。页面显示 status.v4Ip，不让用户填写第二遍 IP |
| 集群、项目、实例 ID | 生成稳定名称、关联标签和清理记录。集群级对象的名字要避免跨项目碰撞 |

后端从目标集群发现 API 版本，用结构化对象生成 YAML 或请求体。NAD 的 spec.config 是 JSON 字符串，cloud-init 的 networkData 是 YAML 字符串，都要单独序列化和校验。用户不应输入 CNI 套接字路径、底层注解、OVN UUID 或主机密钥。

### 5.2 申请、绑定、回收

1. **预检**。认证用户，检查项目归属、配额、网络和镜像权限。确认支持相应字段，私网在目标 VPC 内，外网路由、EIP 状态和存储能力满足要求。对资源做 server dry-run。
2. **预留**。固定私网 IP 要在受管理范围内登记。已有 EIP 需检查类型、外网、归属、其他 NAT 占用和并发申请。用持久化唯一约束或带 resourceVersion 的条件更新防止平台重复分配。仅查询“看起来空闲”无法保证独占。与集群外 IPAM 和其他写入方约定唯一分配者。
3. **创建并等待**。按请求 ID 幂等地创建 VM，等待 DV、VMI 和来宾网络。确认实际接口属于目标 VM，再绑定 FIP。状态滞后时保持“配置中”，不要重复创建地址。
4. **验证**。比对 OvnFip.status 的 ready、v4Eip、v4Ip、vpc。页面分别显示“已绑定”“端口可达”“登录已验证”或“未验证”。从目标客户端位置做授权的业务探测，SSH 主机指纹单独核验。无需平台收集或存储镜像 root 密码。
5. **回收**。先解绑 FIP 并等待规则消失，再释放私网地址或删除 VM，防止旧地址被其他机器复用后收到旧流量。导入的 EIP 默认保留。仅删除平台创建、UID 匹配且无其他引用的对象。集群级 FIP 不可把命名空间级 VM 当作 ownerReference，平台应保留绑定记录并定期核对孤立资源。

## 6. 第一版验收用例

| 输入 | 期望结果 |
|---|---|
| 导入当前网络 | 自动展示正确的 VPC、私网、NAD、外网、.157 路由端口和 .156 现有绑定，不修改物理网卡 |
| 在当前网络只创建一台私网 VM | 创建新克隆、IP 和 MAC，不额外申请 EIP。可参考 [第二台 VM 补丁](examples/second-vm/vm-patch.yaml) |
| 第二台 VM 希望复用第一台已占用的 .156 | 提示已占用，保留原映射 |
| 项目未授权，或 Multus 禁止引用共享 NAD | 在创建系统盘前拒绝，标明缺少项目授权或跨命名空间能力 |
| 同时提交两次绑定 | 同一请求返回现有结果，两个不同请求竞争同一地址时最多一个成功 |
| 重建 VM 或克隆中断 | 检查新旧 UID、盘与映射归属，阻止把未就绪或已回收的私网地址对外暴露 |
| 解绑后删除项目 | 仅清理归项目所有且允许回收的对象，保留导入网络、共享 VPC、路由器端口和黄金盘 |
