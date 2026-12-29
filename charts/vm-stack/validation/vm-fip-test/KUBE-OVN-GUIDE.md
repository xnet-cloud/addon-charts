# 从一次 SSH 登录看懂 Kube-OVN 浮动 IP

**KubeVirt 双网卡虚拟机 · 原理、清单与跨集群迁移**

你在 `master1` 上敲下 `ssh root@192.168.21.156`，登录后执行 `ip -br -4 addr`，却只在虚拟机第二张网卡看到 `10.251.0.11`。这正是这套方案预期的结果。**虚拟机持有私网地址，OVN 负责把访问浮动地址的流量交给它，并把返回流量的源地址换回来。**

本文按本目录的实际清单讲解。想直接操作，打开 [测试步骤](README.md)。准备新环境，打开 [环境准备](setup/README.md)。要改字段或生成第二台 VM，打开 [开发与复用](DEVELOPMENT.md)。

| 你想弄清什么 | 从这里读 |
|---|---|
| IP、掩码、网关、VLAN 和两张网卡 | [1. 看懂网络图](#map) |
| 一次 SSH 怎么去、怎么回，为什么要两个 LAN 地址 | [2. 跟踪一个连接](#flow) |
| 哪个组件做什么，字段之间如何引用 | [3. 从物理网络读到 FIP](#objects) |
| 为什么 VM 要写三遍 IP，为什么有三条路由 | [4. 拆解 04-vm.yaml](#vm) |
| 换集群先问谁、收集什么、如何换算 | [5. 迁移工作表](#move) · [6. 换一套地址演练](#example) |
| 每步成功长什么样、异常时先看哪里 | [7. 分层验收](#verify) · [8. 按现象定位](#trouble) |
| 多台 VM、SSH 身份、数据和回退 | [9. 生命周期与开发边界](#lifecycle) · [10. 上线清单](#checklist) |

> **适用范围**　本例使用 IPv4、KubeVirt、CDI、Multus、Kube-OVN 自定义 VPC、接入物理 LAN 的外部子网，以及支持 NoCloud 的 Ubuntu 黄金镜像。曾经验证的是这套组合下的 VM 创建和从管理节点经 FIP 的 SSH 登录。换集群可复用设计和检查方法。是否能直接使用相同清单，取决于目标集群的网络权限、控制器能力、存储和镜像。文中的地址均有环境归属，不能拿到另一套网络直接占用。

<a id="map"></a>
## 1. 先把四个网络分开

### 1.1 记住这张图

```text
管理节点或其他客户端                       同一 LAN 的客户端
192.168.2.71/20                            例如 192.168.21.80/22
        │ 跨网段，按客户端路由到达                    │ 同网段
        └──────────────────┬────────────────────────┘
                    外部 LAN 192.168.20.0/22
                    物理网关 192.168.23.1
                           │
        网关节点的 eno1 ── OVS 网桥 br-vfip-lan ── VLAN 0（无标签）
                           │
                    外部子网 vfip-lan
                           │
         ┌─────────────────┴────────────────────────────┐
         │ OVN 逻辑路由器 vfip-lan-vpc                  │
         │ 外部端口 192.168.21.157/22                   │
         │ 一对一映射 192.168.21.156 ⇄ 10.251.0.11     │
         │ 私网端口 10.251.0.1/24                       │
         └─────────────────┬────────────────────────────┘
                      私网 10.251.0.0/24
                           │
             private 网卡 10.251.0.11/24
                  ┌────────┴────────┐
                  │  vfip-lan-vm    │
                  └────────┬────────┘
                     podnet 网卡（DHCP）
                           │ KubeVirt masquerade
                   virt-launcher Pod 主网络
                           │
                    集群主 CNI（本例 Calico）
```

这是**逻辑连接图**。同一台服务器可兼任客户端、网关节点和 VM 所在节点。跨节点时，OVN 还需要通过节点间网络把包交给运行 VM 的节点。图中没有假定每个包都会离开本机再绕回来。

| 网络 | 当前值 | 谁使用 | 最容易认错的地方 |
|---|---|---|---|
| 管理网 | `192.168.0.0/20` | `master1` 的管理地址 `192.168.2.71` | 它是 SSH 客户端可能使用的源地址，不能据此推断 EIP 地址池 |
| 外部 LAN | `192.168.20.0/22` | 上游网关、OVN 外部端口、浮动地址 | “外部”表示相对 VPC 在外侧，仍然可以是企业内网 |
| VM 私网 | `10.251.0.0/24` | VPC 私网端口和 VM 的 `private` 网卡 | 一般无需上游直接路由到每台 VM 的私网地址 |
| 集群主网络 | 本例来宾回程配置含 `10.244.0.0/16` | 普通 Pod、承载 VM 的 Pod | 主网络地址、来宾主网卡地址和浮动地址是不同层次的地址。实际 Pod CIDR 以目标集群为准 |

### 1.2 为什么都是 192.168 开头，却不一定在同一个网段

IP 用来选择目的主机或网络。掩码决定地址中多少位是网络前缀。主机通常先查路由表，判断该把包直接交给同一链路的目标，还是先交给某个下一跳。下面用本例手算一次。

| 写法 | 掩码 | 第三个数字的分组大小 | 覆盖范围 |
|---|---|---|---|
| `192.168.2.71/20` | `255.255.240.0` | 256 − 240 = 16 | `192.168.0.0` 至 `192.168.15.255` |
| `192.168.21.156/22` | `255.255.252.0` | 256 − 252 = 4 | `192.168.20.0` 至 `192.168.23.255` |
| `10.251.0.11/24` | `255.255.255.0` | 第三个数字固定 | `10.251.0.0` 至 `10.251.0.255` |

`21` 落在 `20～23` 这组，所以 `.21.156`、`.21.157` 和 `.23.1` 属于同一个 /22。这个 /22 的网络地址为 `192.168.20.0`，广播地址为 `192.168.23.255`。中间还有网关、DHCP 和其他设备占用的地址，能用哪些由网络管理员和地址管理系统决定。

**不要给管理口强行改掩码。** 同一物理口可以承载多个 IP 网段，也可以通过 VLAN 分隔多个二层网络。在本例中，要同时满足两件事。

1. 从管理网能按路由访问外部 LAN。客户端执行 `ip route get 192.168.21.156`，看 `via`、`dev` 和 `src`。实际下一跳由客户端路由决定，不要把外网网关 `192.168.23.1` 硬填成管理网的网关。
2. 网关节点连接 OVN 的物理口能够接入目标 LAN 的二层网络。管理机能通过某条路由访问目标网段，只能证明前一项。后一项需核对交换机端口、VLAN、物理接线和网关节点。

### 1.3 最少需要理解的网络术语

| 术语 | 在这套方案里怎么理解 |
|---|---|
| MAC、二层、ARP | 同一链路上用 MAC 转发以太网帧。IPv4 的 ARP 帮助主机查找下一跳 IP 对应的 MAC。跨网段时，客户端通常先找本地网关的 MAC |
| VLAN | 把一套交换设施分成多个二层网络。交换机可把流量以无标签方式交给服务器，也可传递带标签的流量。VLAN 编号与 IP 第三个数字没有换算关系 |
| 三层、路由、网关 | 路由表达目的前缀、出口和下一跳。普通目的路由优先匹配更具体的前缀。网关要能从所选接口到达 |
| 物理网络与虚拟网络 | 网线、交换机和节点间连通性提供底层传输。OVN 在其上实现逻辑交换机和路由器。跨节点时可能封装额外报头 |
| OVS 与 OVN | OVS 是节点上执行转发的虚拟交换机。OVN 描述逻辑网络及路由、NAT 等规则，并把它们落实到节点 |
| CNI 与 Multus | CNI 是容器网络接入规范。Multus 按网络定义调用不同 CNI 插件，为同一个 Pod 增加网络接口 |
| MTU | 接口可承载的数据包大小上限。封装占用空间，来宾可用 MTU 可能小于物理口 MTU |
| NAT、DNAT、SNAT | NAT 改写地址。DNAT 改目的地址，SNAT 改源地址。SSH 的账号认证发生在 TCP 连接建立以后 |

<a id="flow"></a>
## 2. 跟踪一个 SSH 连接

### 2.1 分清网关、路由器端口、EIP 和私网 IP

| 地址 | 配置归属 | 作用 |
|---|---|---|
| `192.168.23.1` | 上游网络管理员维护 | 外部物理网关。VPC 要去其他网段时可交给它 |
| `192.168.21.157` | `OvnEip`，类型 `lrp` | VPC 逻辑路由器在这条外部子网上的接口地址。lrp 是 Logical Router Port |
| `192.168.21.156` | `OvnEip`，类型 `nat` | 对外提供给客户端使用的地址。由 `OvnFip` 规则把它关联到私网 IP |
| `10.251.0.1` | 私网 Subnet 的 gateway | 来宾第二张网卡访问其他网段时使用的下一跳 |
| `10.251.0.11` | VM 的 `private` 网卡 | SSH 服务最终收到连接的本地地址 |

**申请地址和创建映射是两件事。** `OvnEip` 保留一个外部地址，`OvnFip` 引用已有 EIP 的资源名，并指定私网目标。FIP 不会再消耗一个 LAN 地址。`.157` 也不会成为 SSH 客户端应该连接的地址。

在本例这条外部子网上，假设一个 VPC 共用一个外部端口，每台对外 VM 各做一对一映射，所需地址数为 **1 个路由端口地址 + N 个对外地址**。一台 VM 需要 2 个，两台同时对外需要 3 个。仅接私网的第二台 VM 不增加 LAN 地址用量。若已有可复用的路由端口，只为新增映射计算增量。其他 VPC、其他外部子网或默认外网可能有自己的端口，须另行盘点。

### 2.2 请求如何进入，回复如何回来

假设客户端路由选出的源为 `192.168.2.71`，临时源端口为 `51000`，上游没有做额外源地址转换。端口号只用于演示。

| 观察位置 | 源地址 | 目的地址 | 发生了什么 |
|---|---|---|---|
| 客户端发出 | `192.168.2.71:51000` | `192.168.21.156:22` | 客户端查路由，通过管理网络访问目标 LAN |
| OVN 将请求交入私网 | `192.168.2.71:51000` | `10.251.0.11:22` | FIP 规则把目的地址改成 VM 私网 IP |
| VM 发出回复 | `10.251.0.11:22` | `192.168.2.71:51000` | VM 匹配 `192.168.0.0/20`，经 `private` 交给 `10.251.0.1` |
| 客户端收到 | `192.168.21.156:22` | `192.168.2.71:51000` | 经过同一 OVN 逻辑路由器，返回流量的源地址恢复为 EIP |

外部 LAN 上，负责把包交给 EIP 的设备需要解析该地址的二层邻居。对于本例的集中式映射，流量通过 OVN 外部网关路径进入。不要手动把 `.156` 或 `.157` 配在 `eno1` 或来宾网卡上，否则可能出现重复地址和邻居冲突。

如果客户端就在 `192.168.20.0/22`，它一般直接对 `.156` 做 ARP。来自管理网的客户端通常对自己的下一跳做 ARP，最后一跳路由器才在外部 LAN 解析 `.156`。所以在 `master1` 查不到 `.156` 的本地邻居记录，单凭这一点不能判定 EIP 失败。

### 2.3 为什么能收到包，仍可能连不上

来宾有两张网卡。主网卡通过 DHCP 取得默认路由。若没有更具体的回程路由，收到的 SSH 请求来自第二张网卡，回复却可能走主网卡，绕过原 FIP 的返回路径。上游防火墙、连接跟踪或反向路径检查也可能丢弃这种非对称流量。

来宾用**收到请求时实际看到的源 IP**做回程判断。即使访问的是同一个 `.156`，管理网、LAN 和 Pod 客户端也可能需要不同的回程路由。若出口设备改写了 Pod 源地址，来宾看到的可能是节点地址。先确认源，再写路由。

> **想一想**　新增一位来自 `172.18.40.0/24` 的客户端，原有客户端继续正常。先确认请求能从该网段到达 EIP、来宾看到的源地址、VM 到此源的路由以及上游回程。不能靠给每个网段再申请一个 EIP 来解决回程问题。

<a id="objects"></a>
## 3. 从物理网络读到 FIP

### 3.1 Kubernetes 如何把 YAML 变成实际网络

先认三个字段。`kind` 表示资源类型，`metadata.name` 是被其他对象引用的名字，`spec` 是期望配置。控制器负责落实期望，`status` 记录它观察到的状态。`kubectl apply` 成功只表示 API 接受了清单，还需要等待控制器完成工作。

这里大量使用 CRD，也就是安装组件后扩展给 Kubernetes 的资源类型。某个集群支持 `VirtualMachine`，并不保证它也支持 `OvnFip`。同名资源还要看类型和作用域。

```text
物理侧   ProviderNetwork/vfip-lan
              ↑ Vlan.spec.provider
         Vlan/vfip-lan-vlan
              ↑ Subnet.spec.vlan
         Subnet/vfip-lan ──── OvnEip/vfip-lan-vpc-vfip-lan（lrp）
              │
              └────────────── OvnEip/vfip-eno1-eip（nat）
                                       ↑ OvnFip.spec.ovnEip
VPC 侧   Vpc/vfip-lan-vpc ←── OvnFip/vfip-eno1-map ──→ 10.251.0.11
              ↑ 私网 Subnet.spec.vpc                       ↑
         Subnet/vfip-lan-private                            │
              ↕ 相同 provider                               │
         NAD/vfip-lan-net ←── VM 的 private 网卡 ───────────┘
```

图里的箭头表示引用或地址对应关系。`ProviderNetwork/vfip-lan` 和 `Subnet/vfip-lan` 同名、类型不同。`vfip-eno1-eip` 里的 `eno1` 只是名称的一部分，改这个名字不会切换网卡。

| 谁处理 | 本例的职责 | 排查时先看 |
|---|---|---|
| Kubernetes 与各控制器 | 保存资源、分配工作、记录状态和事件 | 资源是否存在、命名空间、事件、Ready 条件 |
| CDI | 从源 PVC 克隆出 VM 的系统盘 | DataVolume、PVC、存储类、权限 |
| KubeVirt | 管理 VM、运行中的 VMI 和承载它的 virt-launcher Pod，把网络和磁盘呈现给来宾 | VM、VMI、Pod 三者状态 |
| 集群主 CNI 与 Multus | 主 CNI 提供 Pod 主网络，Multus 根据 NAD 调用附加网络插件 | Pod 网络事件、NAD、节点上的 CNI |
| Kube-OVN、OVN、OVS | 管理地址、逻辑网络、外部接入、NAT 及节点实际转发 | Subnet、VPC、OvnEip、OvnFip、逻辑端口和网关 |
| 来宾 cloud-init 与操作系统 | 读入网卡配置，装载路由，启动来宾服务 | 来宾 IP、路由、SSH 监听和控制台 |
| SSH 客户端 | 核验服务器身份，再提交登录认证 | 对应客户端账号的 known_hosts 和握手输出 |

### 3.2 命名空间和权限

[00-namespace.yaml](setup/00-namespace.yaml) 创建 `vm-fip-test`。VM、VMI、Pod、DataVolume、PVC、NetworkAttachmentDefinition（简称 NAD）按命名空间区分。本例的 ProviderNetwork、Vlan、Vpc、Subnet、OvnEip 和 OvnFip 是集群级对象。**换命名空间无法隔离同名 VPC、重复的 EIP 或一块物理网卡。**

主 Chart 通过 `cdi.clone.globalEnabled` 控制全局克隆权限。启用时，ClusterRoleBinding 将 CDI 的 `cdi.kubevirt.io:clone-sourcer` 绑定给 `system:serviceaccounts`，涵盖当前和未来所有命名空间的服务账号。

全局授权允许克隆所有命名空间中的源盘，包括业务 PVC。需要租户隔离时关闭开关，在黄金镜像所在命名空间用 RoleBinding 单独授权。检查 `auth can-i` 返回 yes 只证明特定主体拥有这项权限，不能证明存储和克隆一定成功。参阅 [CDI 克隆授权](https://github.com/kubevirt/containerized-data-importer/blob/main/doc/RBAC.md)。

### 3.3 物理网卡究竟在哪里指定

看 [ProviderNetwork](../network-setup/01-provider-network.yaml) 和 [VLAN](../network-setup/02-vlan.yaml)。按下面的引用链即可从 EIP 反查物理口。

```text
OvnEip.spec.externalSubnet = vfip-lan
 → Subnet.spec.vlan = vfip-lan-vlan
 → Vlan.spec.provider = vfip-lan
 → ProviderNetwork.spec.defaultInterface = eno1
 → nodeSelector 选择 kubernetes.io/hostname=master1 的节点
```

- `defaultInterface` 是参与接入的节点网卡。`nodeSelector` 控制在哪些节点建立提供者网络的网桥。网卡名称不一致时，可按目标版本检查 `customInterfaces`，或拆分网络设计。
- `Vlan.spec.id: 0` 在这里表示从宿主机接口接收和发送无标签流量。接入交换机的 access 口即使内部划在 VLAN 120，也可能向主机交付无标签帧。只有交付给该接口的帧需要带 120 标签时，才考虑配置 `id: 120`。核对 VLAN 子接口、bond 和交换机，避免重复打标签。
- 本例网关节点有 `ovn.kubernetes.io/external-gw=true`。该标签涉及外网网关角色，ProviderNetwork 的选择器涉及物理接口接入，VM 的调度涉及计算位置。这三种选择要分别核对。创建网桥不会自动保证网关选举和 VM 调度正确。
- 若管理员已建好可复用的 ProviderNetwork、Vlan 或外部 Subnet，优先引用现有对象。确认地址池归属和标签后跳过相应创建动作。已有外部子网时，核对路由端口和 NAT EIP 的 externalSubnet，保留管理员配置的地址池。

**管理口风险**　把 `eno1` 接入 OVS 时，原地址与路由可能迁移到 `br-vfip-lan`。即使 IP 数值不变，原生网卡、网桥、网络管理器和交换机的状态也会变化。生产优先使用专用数据口。若必须共用管理口，应先确认带外控制台、网络配置备份、重启后的持久化方案、回退负责人和维护窗口。单靠当前 SSH 会话无法保证可恢复。参阅 [Kube-OVN v1.17 物理网络接入](https://kubeovn.github.io/docs/v1.17.x/en/start/underlay/)。

### 3.4 外部子网和地址池

[外部子网](../network-setup/03-external-subnet.yaml) 由管理员统一维护。[路由器外部端口地址](setup/00-router-eip.yaml) 随 VPC 单独预留，复用 VPC 时也复用它的路由端口。

| 外部子网字段 | 为什么这样填 |
|---|---|
| `protocol: IPv4`、`cidrBlock: 192.168.20.0/22` | 定义被管理的 IPv4 地址范围，必须与实际 LAN 一致 |
| `gateway: 192.168.23.1` | 该 LAN 的真实网关。不能填成 VM 私网网关或浮动地址 |
| `vlan: vfip-lan-vlan` | 选中物理接入关系，从这里追到交换机端口 |
| `excludeIps` | 从可分配范围中排除不归本方案管理的地址。用 `..` 表示闭区间，两端都排除 |

```text
192.168.20.1   … 192.168.21.155     排除
192.168.21.156                       保留给 nat
192.168.21.157                       保留给 lrp
192.168.21.158 … 192.168.23.254     排除，包含真实网关
```

`excludeIps` 只能约束 Kube-OVN 的地址分配。企业 DHCP、手工设置的静态地址和其他集群不会自动读取它。先在外部地址管理系统预留，后在 Kube-OVN 声明。ping 不通不能证明 IP 未占用。

端口资源名 `vfip-lan-vpc-vfip-lan` 由 `<VPC 名>-<外部子网名>` 组成。本例预先固定 `type: lrp` 和 `v4Ip`，由控制器生成 MAC。接着用 [03-eip.yaml](03-eip.yaml) 申请 `type: nat` 的地址。等两项就绪后再创建 VPC，可避免自动分配抢占计划好的地址。目标版本的自动分配行为和名称约定须核对，复用已有端口时不要重复申请。

### 3.5 VPC、私网和 Multus 如何对上

[VPC](setup/01-vpc.yaml) 和 [私网](setup/02-network.yaml) 共定义三个对象。

1. **Vpc**　`enableExternal: true` 启用外网接入。`extraExternalSubnets` 指向额外的 `vfip-lan`。目标集群如果只使用默认外网，要重新核对控制器的默认外网配置、端口分配及路由。不要机械地增加第二条外网连接。
2. **私网 Subnet**　`vpc: vfip-lan-vpc` 把 `10.251.0.0/24` 接到这个逻辑路由器，`gateway: 10.251.0.1` 指定私网端口。`natOutgoing: false` 关闭此子网的通用出站 NAT。本例单独用 OvnFip 做映射。没有绑定 FIP 的 VM 是否能经私网出站，要结合独立的 SNAT、路由和上游策略判断。
3. **NAD**　`spec.config` 外层是 YAML 多行字符串，内层是 JSON。`type: kube-ovn` 选择插件，`cniVersion` 是 CNI 配置版本，`server_socket` 是本节点上插件联系 Kube-OVN 守护进程的路径。目标节点要有对应插件、服务和套接字。改变 YAML 名称不能安装它们。

VPC 的 `staticRoutes` 设置 `policy: policyDst`，按目的地址匹配。`0.0.0.0/0` 表示无更具体路由时，交给外部下一跳 `192.168.23.1`。**这条默认路由属于 VPC 逻辑路由器。** 来宾的默认路由仍由第一张网卡 DHCP 提供，宿主机还保有自己的路由表。三者互不替代。多外网时要重新设计出口优先级与回程，不能给每个外网照抄同一条默认路由。

**两个名为 provider 的字段要分开看。** Vlan 中的 provider 引用物理 ProviderNetwork。私网 Subnet 和 NAD 中的 provider 用于标识这一张附加网络。本例按下列规则拼接。

```text
NAD 名                vfip-lan-net
NAD 命名空间          vm-fip-test
网络标识              vfip-lan-net.vm-fip-test.ovn
固定私网 IP 注解      vfip-lan-net.vm-fip-test.ovn.kubernetes.io/ip_address
固定私网 MAC 注解     vfip-lan-net.vm-fip-test.ovn.kubernetes.io/mac_address
```

NAD 的 JSON、私网 Subnet 的 provider 和 VM 模板注解前缀要同步变化。`multus.networkName` 引用当前命名空间中的 NAD 名。Multus 让插件把附加接口接到承载 VM 的 Pod，KubeVirt 再把这条网络交给来宾。**本例没有给每台 VM 从 eno1 直接派生一张 LAN 网卡。** 私网可以跨计算节点，外部网关承担与物理 LAN 的连接。

### 3.6 映射最后在哪里建立

[05-fip.yaml](05-fip.yaml) 的 `spec.ovnEip` 填 `vfip-eno1-eip` 这个资源名，`spec.vpc` 填逻辑路由器名，`spec.v4Ip` 填 VM 私网 IP。`type: centralized` 表示本例使用集中式网关路径。其他模式的节点接入、转发位置和可用字段需要单独验证。

OVN 中预期出现 `dnat_and_snat`，外部地址 `192.168.21.156` 对应逻辑地址 `10.251.0.11`。映射按地址生效，VM 直接从主网卡发出的流量仍走主网卡的实际出口。**这项映射没有限定 TCP 22。** 若要求只开放 SSH，应配套核对来宾防火墙及上游 ACL，或者另行评估按端口转发的方案。参阅 [Kube-OVN v1.17 的 OVN EIP、FIP 与 SNAT](https://kubeovn.github.io/docs/v1.17.x/en/vpc/ovn-eip-fip-snat/)。

<a id="vm"></a>
## 4. 拆解 04-vm.yaml

打开 [04-vm.yaml](04-vm.yaml)，可以按下面的层次阅读。

### 4.1 从镜像到运行中的机器

```text
源 PVC  default/ubuntu-k8s-golden
             │ CDI 克隆
             ▼
目标 DataVolume 与 PVC  vm-fip-test/favorite-clone
             │ 作为 os 磁盘
             ▼
VirtualMachine → VirtualMachineInstance → virt-launcher Pod → 来宾操作系统
     期望状态           一次运行实例              承载进程          实际登录目标
```

| 字段 | 作用与迁移判断 |
|---|---|
| `metadata.name / namespace` | 标识 VM。`labels.lab` 方便筛选。`kubevirt.io/domain` 用于关联和查找对应 Pod。修改 VM 名时同步核对标签、主机名和查询命令 |
| `runStrategy: Always` | 控制器按持续运行的目标管理 VMI。直接删除某个 Pod 或 VMI 可能触发新的运行实例，无法代替系统盘重建 |
| `dataVolumeTemplates` | 克隆请求随 VM 创建。`source.pvc.namespace/name` 指向黄金盘。模板名与 `volumes[].dataVolume.name` 要相同。新 VM 必须使用独立目标盘名 |
| `storage.resources.requests.storage: 75Gi` | 当前克隆的存储请求。目标容量要满足源数据、卷模式和文件系统开销。这里未固定存储类，先查新集群默认 StorageClass、CDI StorageProfile、配额和克隆方式 |
| `domain.cpu.cores: 1` | 设定来宾 CPU 拓扑中的核数。`resources.requests.cpu: "1"` 参与调度。两者含义不同 |
| `resources.requests.memory: 2Gi` | 当前内存请求。实际调度还需考虑虚拟化进程开销、节点可用资源和 KVM 支持 |
| `terminationGracePeriodSeconds: 15` | 停止时留给来宾退出的时间。数据库等有状态负载要按真实关机时间评估 |
| `disks / volumes` | `os` 和 `init` 分别按名字配对。`os` 用 virtio、启动序号 1。`init` 呈现 NoCloud 初始化数据。镜像需支持相应磁盘、网卡驱动 |
| `cloudInitNoCloud.userData` | 本例只设置 hostname。镜像需要自行提供可用账号、SSH 服务和准入策略。换成默认禁用 root 密码的镜像，照抄此清单不会开启 root 登录 |

黄金盘制作时应按镜像流程关机、一致性检查并清理旧的实例初始化状态。确保每台新机能独立初始化主机身份。已有系统盘上的 cloud-init 可能已执行过按实例运行的模块，单改模板不能保证所有来宾配置重新执行。参阅 [KubeVirt 存储](https://kubevirt.io/user-guide/storage/disks_and_volumes/) 和 [NoCloud 初始化](https://kubevirt.io/user-guide/virtual_machines/startup_scripts/)。

### 4.2 两张网卡如何对应三个配置位置

| 层次 | 第一张 `podnet` | 第二张 `private` |
|---|---|---|
| `networks` 决定接入哪里 | `pod: {}`，Pod 主网络 | `multus.networkName: vfip-lan-net`，附加网络 |
| `domain.devices.interfaces` 决定交付方式 | `masquerade: {}`，KubeVirt 在来宾与 Pod 主网络之间做地址转换 | `bridge: {}`，经承载 Pod 内的桥接把附加网络交给来宾 |
| KubeVirt 虚拟网卡 MAC | `02:00:fa:22:01:10` | `02:00:fa:22:01:11` |
| cloud-init 如何识别 | `match.macaddress` 匹配第一枚 MAC | `match.macaddress` 匹配第二枚 MAC |
| 来宾 IP 和路由 | `dhcp4: true`，取得主网络配置与默认路由 | `dhcp4: false`，显式配置 `10.251.0.11/24` 和三条回程路由 |

`interfaces[].name` 与 `networks[].name` 要配对。来宾里的实际接口名可能是 `enp1s0` 和 `enp2s0`，也可能完全不同。`networkData.ethernets` 使用 MAC 匹配，避免依赖来宾枚举顺序。示例把 MAC 写成带引号的小写字符串，迁移时保持格式，在同一网络中避免重复。

这里有两处桥接。ProviderNetwork 在宿主机侧把物理网卡接到 OVS，`private.bridge` 在 VM 承载侧把附加网络交给虚拟网卡。两处处于不同位置。`podnet.masquerade` 和对外 FIP 也是两套独立的地址转换。参阅 [KubeVirt 网络绑定](https://kubevirt.io/user-guide/network/interfaces_and_networks/)。

### 4.3 为什么私网 IP 写了三遍

| 写在哪里 | 谁读它 | 写错时可能看到什么 |
|---|---|---|
| VM 的 `spec.template.metadata.annotations`，以 `/ip_address` 结尾 | Kube-OVN 为实例分配、登记地址 | 插件分配了另一地址，或分配冲突导致 Pod 网络创建失败 |
| `networkData.ethernets.private.addresses` | 来宾系统使用这个带前缀长度的地址 | 集群里显示正确，来宾没有对应地址或掩码错误 |
| `05-fip.yaml` 的 `spec.v4Ip` | OVN 决定把进入 EIP 的包送到哪里 | FIP 就绪，但目标是错误的私网地址 |

同样，第二张网卡 MAC 要在 VM 模板注解、虚拟网卡和来宾匹配条件中一致。第一张 MAC 要在虚拟网卡和来宾匹配条件中一致。**VM 名对了并不保证映射目标对了**，本例 FIP 直接引用地址。

### 4.4 三条回程路由为什么都经 10.251.0.1

| 目的前缀 | 包要回到谁 | 何时调整 |
|---|---|---|
| `192.168.20.0/22` | 外部 LAN 客户端 | 换外部 LAN 时调整。来宾的 private 卡在 10.251.0.0/24，外部 LAN 对来宾仍是远端 |
| `192.168.0.0/20` | 管理网客户端，例如 `192.168.2.71` | 换管理网、堡垒机、VPN 或出口 NAT 时，按实际到达的源网段选择 |
| `10.244.0.0/16` | 源地址保持为 Pod IP 的客户端 | 先确认 Pod CIDR 和源地址转换。如果节点已做 SNAT，往往应核对节点源网段 |

`via: 10.251.0.1` 必须能从 `10.251.0.11/24` 直接到达。这些是按**目的前缀**选路的规则，也会影响 VM 主动访问这些地址。尤其是指向整个 Pod CIDR 的路由，可能把原本应走主网卡的集群访问引向私网。需要同时测试来宾访问业务 Pod、DNS、服务和管理端。若同一目的网段要随源地址或入接口选择不同出口，应评估策略路由与镜像支持，不能继续叠加相互冲突的静态路由。

`mtu: 1400` 是本环境第二张网卡的取值。跨节点隧道、云网络、加密和物理口上限都会影响可用 MTU。先查 CNI 及实际接口，再从两端用允许的报文大小做路径测试。IPv4 无选项时，`ping -M do -s 1372 <目标>` 测试约 1400 字节 IP 包，包含 20 字节 IPv4 和 8 字节 ICMP 头。目标需允许 ICMP，单个超时无法单独证明 MTU 不对。参阅 [cloud-init 的网络配置 v2](https://docs.cloud-init.io/en/latest/reference/network-config-format-v2.html)。

<a id="move"></a>
## 5. 换集群之前先填一张工作表

不要从全局替换 IP 开始。先和目标集群管理员确认下列信息。可复制这张表填写最后一列。

| 向谁确认 | 需要拿到的信息 | 本例参照 | 目标集群填写 |
|---|---|---|---|
| 平台管理员 | 集群上下文、Kubernetes、KubeVirt、CDI、Multus、Kube-OVN 版本及资源权限 | 以本地清单使用的 API 为基线 | ____ |
| 平台管理员 | 主 CNI、Pod CIDR、Service CIDR、节点网段、VPN 与跨集群路由 | 主网 Calico，回程示例含 10.244.0.0/16 | ____ |
| 网管 | 外部网关节点、节点标签、可用物理口或 bond、是否与管理口共用 | master1 / eno1 | ____ |
| 网管 | 接口收发标签方式、交换机 VLAN、允许额外 MAC 和 IP、ARP 与防伪策略 | 无标签 | ____ |
| 网管 | LAN CIDR、网关、DHCP 排除、可独占的外部地址、路由与防火墙 | /22，.23.1，.21.156 和 .21.157 | ____ |
| Kube-OVN 管理员 | 现有 ProviderNetwork、Vlan、外部 Subnet、默认外网、网关机箱和可用 MTU | vfip-lan、vfip-lan-vlan | ____ |
| 网络与应用负责人 | 私网 CIDR、网关、静态 IP、实际客户端源网段、回程和服务端口 | 10.251.0.0/24，SSH 22 | ____ |
| 存储管理员 | 源 PVC、默认存储类、卷模式、容量、跨命名空间克隆权限、回收策略 | default/ubuntu-k8s-golden，75Gi 请求 | ____ |
| 镜像负责人 | 虚拟化驱动、NoCloud、网卡配置渲染器、授权登录账号、访问凭据交付方式 | Ubuntu 黄金镜像 | ____ |
| 运维负责人 | 控制台、备份、切换窗口、回退责任人、旧环境保留期 | 迁移前必须明确 | ____ |

### 5.1 哪些集群能直接沿用

| 目标情况 | 建议路线 |
|---|---|
| 已有兼容 Kube-OVN、Multus、外部网关及可用地址 | 引用管理员提供的对象，先检查作用域和外部端口，再按需创建私网、NAD、VM 与 FIP |
| 主 CNI 与本例不同 | 先确认 Multus 能保留主网络，Kube-OVN 能作为附加网络运行。测双网卡、DNS、MTU、回程与跨节点通信 |
| 云主机只允许平台登记的 IP 或 MAC，无法接入指定 VLAN | 先确认平台是否支持额外 IP、路由交付及地址防伪放行。若不支持，改用云平台浮动 IP、负载均衡或受管路由方案，重新评估暴露方式 |
| 只有可路由的三层连接，网关节点无法接入目标二层网络 | 本例基于 LAN 的接入方式不具备前提。先由网管提供可用外部子网或设计受支持的路由发布方式 |
| 缺少 Kube-OVN NAT CRD 或无权操作集群级网络 | 由管理员补齐并验收，或切换到平台已有的服务暴露能力。仅复制 namespace 里的 VM 清单无法创建整条链路 |
| IPv6、双栈、多出口或跨集群搬迁运行中 VM | 需要另行设计地址族、邻居发现、路由策略、存储和切换流程。本文验证的是 IPv4 从黄金盘创建新 VM |

**迁移模板与迁移现有数据要分开规划。** 在新集群引用同名 PVC 不会自动复制源镜像。要保留业务数据、增量写入、应用身份或证书时，先完成镜像分发、备份恢复和一致性检查，再切换流量。

### 5.2 用目标 API 确认能力

以下是管理机上的只读检查。目标环境如果使用不同资源名、节点或命名空间，按实际替换。`kubectl config current-context` 应在每次变更前核对。

```bash
kubectl config current-context
kubectl version
kubectl get nodes -o wide
kubectl api-resources --api-group=kubeovn.io
kubectl api-resources --api-group=kubevirt.io
kubectl api-resources --api-group=cdi.kubevirt.io
kubectl api-resources --api-group=k8s.cni.cncf.io
kubectl explain vpcs.spec.extraExternalSubnets --api-version=kubeovn.io/v1
kubectl explain ovn-fips.spec --api-version=kubeovn.io/v1
kubectl get storageclass
kubectl get pods -A -o wide
```

能列出 CRD 只说明 API 存在。还需核对控制器版本、DaemonSet 在目标节点是否就绪、网络插件和外部网关是否启用。字段名或模式与本文不一致时，依实际 CRD、对应版本文档和一次独立测试确认。

<a id="example"></a>
## 6. 换一套地址，完整推演一次

下面是**假设值**，用于练习字段推导。`192.0.2.0/24` 是文档示例网段，不可直接投产。假定网管交付一个 /27，主机口收到带标签的帧，已经核准两枚外部地址。

| 新条件 | 推导与要改的地方 |
|---|---|
| 节点标签匹配 `edge-a`，物理口 `ens6`，VLAN 120 | 改 `../network-setup/01-provider-network.yaml` 的选择器、defaultInterface 和 `../network-setup/02-vlan.yaml` 的 id。确认网关节点具备这条链路 |
| 外部网 `192.0.2.64/27`，网关 `192.0.2.65` | /27 共 32 个地址，网络地址 .64，广播 .95，主机范围 .65 到 .94。改外部 Subnet 和 VPC 默认下一跳 |
| 预留 `192.0.2.70` 做 EIP，`192.0.2.71` 做路由端口 | 两个池外区间为 `192.0.2.65..192.0.2.69` 与 `192.0.2.72..192.0.2.94`。分别修改 `03-eip.yaml` 和 `setup/00-router-eip.yaml` 的 v4Ip |
| 新 VPC 名 `lab-vpc`，外部 Subnet 名 `lab-uplink` | lrp OvnEip 名 `lab-vpc-lab-uplink`。同步 externalSubnet、extraExternalSubnets、私网 vpc、FIP 的 vpc。若 EIP 改名，也要改 FIP 的 ovnEip |
| 目标命名空间 `lab-a`，NAD 名 `net-a` | provider 为 `net-a.lab-a.ovn`。两条注解前缀为 `net-a.lab-a.ovn.kubernetes.io/`。同步 Namespace、NAD、VM、Multus、探测 Pod 和授权 subject |
| 私网 `172.22.8.0/24`，网关 `172.22.8.1`，VM `172.22.8.20` | 调整私网 Subnet、VM 注解、来宾 `172.22.8.20/24`、所有私网下一跳和 FIP 的 v4Ip。为两张网卡分配唯一 MAC |
| 客户端为外部 LAN 和管理网 `10.60.0.0/16` | 来宾通过 `172.22.8.1` 回到 `192.0.2.64/27` 和 `10.60.0.0/16`。目标集群 Pod 网段未知时，不沿用原 Calico 路由 |
| 新源盘为 `images/ubuntu-base` | 修改 VM 的 source.pvc 和授权所在源命名空间。重新核定容量、账号和克隆权限。探测目标改为 `192.0.2.70` |

用上述值在纸上验算。客户端连 `192.0.2.70:22`，FIP 指向 `172.22.8.20:22`。客户端源是 `10.60.8.9` 时，来宾去往该源的路由应经 `172.22.8.1`。VPC 再根据路由表把包送往上游 `192.0.2.65`，客户端看到回包源为 `192.0.2.70`。`192.0.2.71` 只给该 VPC 外部端口使用。

如果同一 VPC 再加一台对外 VM，并且网管另行批准 `192.0.2.72`，第二段排除范围起点要改成 `192.0.2.73`。新增一对独立的 OvnEip 和 OvnFip，继续使用原 lrp。若新地址不连续，应重新拆分区间，逐个核对放开的地址，不能直接放开中间的全部地址。

<a id="verify"></a>
## 7. 按依赖顺序验收，每一步都留下证据

[环境准备](setup/README.md) 给出逐文件操作命令。下面说清为什么有先后顺序。变更在维护窗口内由对应负责人执行。以下检查以本例名称为准。

| 阶段 | 资源或文件 | 继续下一步的条件 |
|---|---|---|
| 0 | 目标集群、镜像、[命名空间](setup/00-namespace.yaml) 和按需克隆授权 | 上下文正确、源盘 Bound、容量足够、所需权限明确 |
| 1 | [物理接入](../network-setup/README.md) | 选择器仅命中计划节点，ProviderNetwork 就绪，交换机标签正确，节点管理连接和原有路由仍正常 |
| 2 | [外部子网](../network-setup/03-external-subnet.yaml) → [lrp](setup/00-router-eip.yaml) | 两个地址没有被其他系统占用。lrp 为 .157，MAC 已分配且 READY 为 true |
| 3 | [VPC](setup/01-vpc.yaml) → [私网、NAD](setup/02-network.yaml) → [EIP](03-eip.yaml) | 外部端口和私网端口都存在，网关机箱有效，默认下一跳正确，NAD 和 provider 对应 |
| 4 | [VM](04-vm.yaml) | 克隆成功、VM Ready、VMI Running、来宾配置完成，private 地址和到客户端的路由正确 |
| 5 | [FIP](05-fip.yaml) | FIP READY、内外 IP 正确，逻辑路由器有对应 NAT 规则 |
| 6 | 客户端、[可选 Pod 探测](checks/06-probe.yaml) | 从每类实际来源分别验证目标端口、身份和登录。保留源地址、时间、VM UID 与结果 |

### 7.1 部署前检查渲染结果

在本目录执行。`kubectl kustomize .` 在本地渲染，[kustomization.yaml](kustomization.yaml) 只组合 EIP、VM、FIP。`--dry-run=server` 会访问当前集群进行校验，不保存对象。命名空间和相关前置条件需要已满足。渲染顺序不保证控制器完成的先后，新环境按上表分步实施。

```bash
kubectl kustomize .
kubectl apply --dry-run=server -k . -o name
kubectl patch --local -f 04-vm.yaml --type=json --patch-file examples/second-vm/vm-patch.yaml -o yaml
```

第二条通过不表示 VLAN、存储、路由或密码已验证。第三条只生成第二台机器的清单，检查输出的 VM 名、磁盘名、IP 和两枚 MAC，确认没有覆盖第一台。

### 7.2 从 Kubernetes 和 OVN 看链路

```bash
kubectl get node master1 -L ovn.kubernetes.io/external-gw
kubectl get provider-networks/vfip-lan vlans/vfip-lan-vlan -o wide
kubectl get subnets/vfip-lan subnets/vfip-lan-private vpcs/vfip-lan-vpc -o wide
kubectl get ovn-eip vfip-eno1-eip vfip-lan-vpc-vfip-lan -o wide
kubectl -n vm-fip-test get network-attachment-definition vfip-lan-net -o yaml
kubectl -n vm-fip-test get vm,vmi,dv,pvc -o wide
kubectl -n vm-fip-test get pods -l kubevirt.io/domain=vfip-lan-vm -o wide
kubectl get ovn-fip vfip-eno1-map -o wide
```

若管理员允许只读访问 OVN，且部署方式与本例一致，可执行以下查询。其他集群的 namespace、Deployment 和容器名可能不同。

```bash
kubectl -n kube-system exec deploy/ovn-central -c ovn-central -- ovn-nbctl show vfip-lan-vpc
kubectl -n kube-system exec deploy/ovn-central -c ovn-central -- ovn-nbctl lr-route-list vfip-lan-vpc
```

检查四件事。私网端口地址为 `10.251.0.1/24`，外部端口为 `192.168.21.157/22` 且有网关机箱，默认路由下一跳为 `192.168.23.1`，NAT 的 external IP 和 logical IP 分别是 `.156` 和 `10.251.0.11`。只看到 NAT 规则，仍需继续核对端口和路由。优先修正期望清单和控制器状态，不把某个集群的数据库 UUID 或手工数据库修改带到另一套环境。

### 7.3 从来宾看地址、出口和服务

SSH 未通时可从 KubeVirt 控制台进入。安装并授权 virtctl 的环境可以使用 `virtctl console vfip-lan-vm -n vm-fip-test`。下列命令在 Linux 来宾内执行。

```bash
ip -br link
ip -br -4 address
ip route
ip route get 192.168.2.71 from 10.251.0.11
ip route get 192.168.21.80 from 10.251.0.11
cloud-init status --long
ss -lnt
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

用真实客户端源 IP 替换示例。私网回程预期包含 `via 10.251.0.1` 和第二张网卡。`ss -lnt` 应看到 SSH 监听可从私网访问的地址和端口。仅监听 `127.0.0.1:22` 时，FIP 无法把这个服务变成对外监听。`ssh-keygen -lf` 展示公钥指纹，切勿导出主机私钥。

### 7.4 从真正的使用者位置验收

| 发起位置 | 要验证的内容 | 能得出的结论 |
|---|---|---|
| 外部 LAN 的另一台机器 | 到 EIP 的邻居解析、SSH 端口、登录 | 外部二层接入及服务是否可用 |
| 管理节点或堡垒机 | 客户端源地址、跨网段路由、回程、登录 | 管理网访问是否可用 |
| 普通业务 Pod | 使用实际业务路径连接目标端口，按需做 ICMP 测试 | 还受到主 CNI、SNAT、网络策略和物理出口影响 |

```bash
ip route get 192.168.21.156
ssh -v -o ConnectTimeout=5 root@192.168.21.156
```

上面第一条适用于 Linux 客户端。ICMP、TCP、用户认证分别检验不同能力。Pod 示例只发三次 ping，成功无法代替业务端口测试，失败也需要先确认网络是否允许 ICMP。单节点自测通过以后，仍应安排物理 LAN 的独立客户端和多节点路径验证。

<a id="trouble"></a>
## 8. 按现象定位，先找出在哪一层停止

| 看到的现象 | 优先检查 | 判断依据 |
|---|---|---|
| API 不认识某个 kind 或字段 | 目标 CRD、API 版本、控制器能力 | `kubectl api-resources`、`kubectl explain` 和准入返回的字段路径 |
| VM 长时间 Provisioning | 源 PVC、克隆授权、存储类、容量与配额 | `kubectl -n vm-fip-test describe dv favorite-clone` |
| Pod 卡在创建网络 | Multus、NAD 名、provider、插件和节点守护进程 | `kubectl -n vm-fip-test describe pod <实际Pod名>` 中的 CNI 事件 |
| VMI Running 但来宾没有私网 IP | MAC 匹配、镜像驱动、NoCloud、网络渲染器 | 对照 VM 注解与来宾的 `ip -br link`、`ip -br -4 addr` |
| EIP 无法分配 | 子网归属、排除范围、冲突和剩余容量 | `kubectl describe ovn-eip vfip-eno1-eip`。本例两个地址都已分配后剩余为 0 是预期状态 |
| 已有 NAT 却访问超时 | 上游路由、VLAN、网关机箱、端口、来宾回程和 ACL | 对比本节三类客户端，从最近的成功点往下查 |
| TCP 明确返回 Connection refused | 目标监听、服务启动状态、主动拒绝规则 | 先查来宾 `ss -lnt`，再核对实际映射目标 |
| 能 ping，小包正常，大流量卡顿 | MTU、封装、路径 MTU 发现和防火墙 | 两端对照接口 MTU、不同报文大小与真实业务流量 |
| 主机身份变更警告，随后禁用密码认证 | **客户端记录的主机指纹** | 先核对当前 VM 身份和 FIP 归属，见下一节 |
| 已确认主机身份，随后密码被拒绝 | 镜像账号、口令、锁定状态、sshd 策略 | 通过可信控制台检查账号与 SSH 日志。无需改动 VLAN 和 EIP |

记录问题时，保留 VM UID、Pod 名和时间。Pod 名、IP 和启动日志都可能随重建变化。共享日志之前清除令牌、密码、用户数据和私钥。

<a id="lifecycle"></a>
## 9. 生命周期与开发边界

### 9.1 为什么重建后会出现 SSH 指纹警告

SSH 包含两个方向的身份验证。第一步，客户端确认对端是不是预期服务器，依据是服务器主机公钥。第二步，服务器确认登录用户，依据可以是密码或用户公钥。`known_hosts` 保存客户端见过的服务器公钥，不保存 VM 的 root 密码。

同一台客户端、同一个 IP、相同的 root 密码，遇到一块新克隆系统盘时，服务器身份仍可能变化。OpenSSH 可能在第二步之前停止，或限制密码认证。此时修改 VM 的 root 密码无法解决第一步问题。VM 模板也无法直接更改其他机器上每个用户的信任记录。

**重复重建时建议将客户端记录与 VM 生命周期对应。** 在有 kubectl 权限的管理机上，先检查集群上下文、VM UID、正在运行的 Pod 和控制台指纹。

```bash
kubectl -n vm-fip-test get vm vfip-lan-vm -o custom-columns=NAME:.metadata.name,UID:.metadata.uid
kubectl -n vm-fip-test get pods -l kubevirt.io/domain=vfip-lan-vm -o wide
kubectl -n vm-fip-test logs -l kubevirt.io/domain=vfip-lan-vm -c guest-console-log --tail=-1 | grep ED25519
ssh-keygen -F 192.168.21.156 -l
```

确认只有预期运行实例。若日志已轮转、没有 guest-console-log 容器或出现多个实例，改用受信任的控制台进入目标来宾，读取 `/etc/ssh/ssh_host_ed25519_key.pub` 的指纹。不要仅根据同一条未验证网络连接返回的公钥判断身份。

在当前 Linux 管理机上，可以用下面一条命令让 OpenSSH 按 VM UID 查找和保存主机身份。执行前确认上一条查询返回了有效 UID，首次连接仔细核对指纹。该示例使用本镜像支持的 ED25519，其他镜像按实际算法核验。

```bash
ssh -o StrictHostKeyChecking=ask -o HostKeyAlgorithms=ssh-ed25519 -o HostKeyAlias="$(kubectl -n vm-fip-test get vm vfip-lan-vm -o jsonpath='{.metadata.uid}')" root@192.168.21.156
```

- `HostKeyAlias` 改变客户端查找主机身份时用的名字，网络连接目标仍然是 `192.168.21.156`。它不会自动信任新 VM，也不会向来宾注入密钥。参阅 [OpenSSH 客户端配置](https://man.openbsd.org/ssh_config#HostKeyAlias)。
- 删除 VM 再创建时，VM UID 变化。同一 VM 的普通重启一般保留 VM UID。若在相同 UID 下更换了系统盘或主机密钥，仍需重新核验。
- 没有 kubectl 的普通 LAN 客户端可以继续按 IP 登录。确认旧实例已退役，且新指纹已经从独立可信渠道核实后，才在**实际发起 SSH 的客户端账号**下执行 `ssh-keygen -R 192.168.21.156`，再连接并对照指纹。无需清空整个 known_hosts 或关闭严格校验。
- 这套模板没有为多台机器复制同一组主机私钥，也没有额外挂载密钥盘。生产批量运维可另行设计 SSH 主机证书和可信 CA。来宾账号应按组织策略管理，避免把共享 root 密码当作通用接口。

### 9.2 增加新机器要区分共享资源和实例资源

| 通常由环境共享 | 每台 VM 独立 | 按需申请 |
|---|---|---|
| 物理接入、VLAN、外部子网、同一 VPC 的路由器外部端口、私网、同一命名空间可用的 NAD | VM 名、系统盘、主机名、两枚 MAC、私网 IP、主机身份 | 每个独立对外映射需要专属 EIP、FIP 和相应安全策略 |

[第二台 VM 的补丁](examples/second-vm/vm-patch.yaml) 从主模板生成 `vfip-lan-vm-02`，使用 `favorite-clone-02` 和 `10.251.0.12`。它没有为第二台机器占用 `.156`。使用前确认地址仍空闲。补丁中的 `test` 检查列表位置，`~1` 表示 JSON Pointer 路径中的斜杠。若修改主模板的网卡或磁盘顺序，要核对下标。`userData` 和 `networkData` 是 YAML 字符串，补丁整体替换它们，主模板改路由或 MTU 后也要同步检查。

后续做成平台时，可按四组输入建模。环境层提供网络和存储能力，租户层提供命名空间与 VPC，实例层提供镜像、规格和网卡，暴露层提供 EIP、目标私网 IP 和访问策略。建议由同一份实例参数生成注解、MAC、cloud-init 和 FIP，避免不同字段独立录入。校验至少覆盖地址越界、地址冲突、MAC 重复、网关可达、目标 VPC 一致和系统盘重名。

### 9.3 删除和回退

| 操作 | 影响 | 回退前注意 |
|---|---|---|
| 只解绑 FIP | 对外映射撤销，VM、系统盘和 EIP 可保留 | 重新绑定前核对目标地址仍归这台 VM |
| 删除并重建 `04-vm.yaml` | 本模板会回收 VM 管理的克隆盘，重新从黄金镜像开始 | 先备份业务数据，先解绑映射，等旧 VM、DV 和 PVC 退出再复用名称和 IP。底层存储是否保留取决于回收及备份策略 |
| 删除 EIP | 地址可被重新分配 | 先确认所有引用均已解除，并同步外部地址管理记录 |
| 修改或删除 VPC、lrp、VLAN、ProviderNetwork | 可能同时影响多台机器和管理链路 | 先做依赖清单、带外登录测试和维护计划。禁止把整目录删除当作回退方式 |
| 跨集群切换同一个 LAN 地址 | 两个环境同时宣告同一地址会产生冲突 | 先用独立测试地址验收。切换时先停旧映射并确认旧侧不再持有或宣告该地址，再启用新侧。回退反向操作，避免双活冲突 |

<a id="checklist"></a>
## 10. 上线前最后核对

- [ ] 我知道 SSH 的发起端是谁，它实际使用哪个源 IP 和哪个客户端账号。
- [ ] 网管已确认外部 LAN、网关、VLAN 交付方式、可用地址和交换机策略，管理口有带外回退路径。
- [ ] 目标集群支持所需 CRD、CNI、外部网关和存储能力。每个选定节点都满足对应条件。
- [ ] 外部地址池只放开批准的 IP，路由端口与 NAT 地址分开，其他集群没有同时使用这些地址。
- [ ] NAD、Subnet、VM 注解、来宾配置和 FIP 的引用已经逐项比对。实例之间没有复用 MAC、盘名或私网 IP。
- [ ] 在真实来宾里验证了 IP、默认路由、各类客户端回程、DNS、MTU 和应用端口。
- [ ] 至少从预期开放的每类客户端实测过业务访问，也验证了不应开放的来源或服务受到限制。
- [ ] 有可信的 SSH 指纹核验方式。重建前完成了备份和恢复演练，明确了哪些资源由谁保留和回收。

**掌握这套方案的判断标准**　给出一台新机器和一个新集群，你能从外部地址追到物理网卡，从私网地址追到来宾接口，再从来宾路由表解释回复如何回到客户端。三段都能用实际输出证明，才能判断这次迁移已经完成。
