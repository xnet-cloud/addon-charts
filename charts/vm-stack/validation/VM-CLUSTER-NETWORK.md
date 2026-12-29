# 从物理网卡到虚拟机里的 Kubernetes

对应 [公共外网](network-setup/README.md)、[双节点集群](vm-cluster/README.md)、[Chart 参数](../values.yaml) 和 [VM 启动代码](../files/vm-cluster/bootstrap.py)。本例使用 IPv4、双网卡、Kube-OVN v1.17.5。下面把 Master 私网 IP 假设为 `10.252.0.10`，Worker 为 `10.252.0.11`，这两个地址只用于讲解，实际值由系统分配。

## 1. 先分清两个集群和三条路

**宿主集群** 是运行 KubeVirt 的现有 Kubernetes。它把一台 VM 放在一个名为 virt-launcher 的 Pod 中运行。**子集群** 是在两台 VM 内用 kubeadm 创建的另一个 Kubernetes。两个集群各自有节点、Pod、Service 和 DNS。文中的 master1 是物理节点，lab-master 是来宾 VM。

```text
物理 LAN 客户端
  │ SSH 到 192.168.21.156
  ▼
master1 的 eno1 ── OVS 网桥 br-vfip-lan ── 外部子网 vfip-lan
                                            │
                           路由器外部接口 192.168.21.157/22
                         ┌───────────────────────────────────┐
                         │  OVN 逻辑路由器 admin-lab-vpc     │
                         │  FIP 将 .156 映射到 10.252.0.10   │
                         └───────────────────────────────────┘
                           路由器私网接口 10.252.0.1/24
                                            │
             私网 admin-lab  10.252.0.0/24 ─┴──────────┐
                       │                               │
                 ovn0  .10                        ovn0  .11
              ┌──────────────┐                 ┌──────────────┐
              │  lab-master  │◄── 私网 6443 ───│ lab-worker01 │
              └──────────────┘                 └──────────────┘
                  uplink                           uplink
                     │                                │
          Master 的 launcher Pod             Worker 的 launcher Pod
                     ▲                                │
                     └──── 宿主 Service lab-join:8080 ◄┘
```

图中路由器、交换机和 NAT 是 OVN 实现的逻辑功能。OVS 是节点上实际处理报文的软件交换机。图展示逻辑路径，虚拟机可以运行在不同宿主节点。两台 VM 同属一个私网，正常情况下彼此通信直接走私网，不绕物理网关。

| 想做的事 | 流量从哪里到哪里 | 依赖 .156 吗 |
|---|---|---|
| 获取入群参数 | Worker uplink → 宿主 DNS、lab-join:8080 → Master uplink | 否 |
| kubeadm join、访问 API | Worker ovn0 → Master 私网 IP:6443 | 否 |
| 跨 VM 的子集群 Pod 通信 | 子集群 Calico 将报文封装，经两台 VM 的 ovn0 传递 | 否 |
| 从 LAN 登录 Master | LAN → .156:22 → OVN NAT → Master ovn0:22 | 是 |
| VM 普通主动访问外部 | 通常从 uplink 经宿主 Pod 网络发出，受宿主网络连通性限制 | 否 |

**理解三个网关**。VM 的普通默认网关由 uplink 的 DHCP 给出。VM 从私网地址回复外部请求时使用 `10.252.0.1`。OVN 路由器转发到其他物理网段时使用 `192.168.23.1`。它们各自负责一段路。

## 2. network-setup，管理员如何把 OVN 接到物理 LAN

### [01-provider-network.yaml](network-setup/01-provider-network.yaml) 选择物理出口

| 字段 | 本例含义 | 换环境如何确定 |
|---|---|---|
| `kind: ProviderNetwork`、`metadata.name: vfip-lan` | 给一组通往同一物理网络的节点网卡起名。后面的 Vlan 按名称引用 | 优先核对已有 ProviderNetwork。新建时名称要短，v1.17 文档限制在 12 字符内 |
| `spec.defaultInterface: eno1` | 在匹配节点上，将 eno1 接入 OVS 网桥 br-vfip-lan | 在节点用 `ip -br link`、`ip -br addr`、`ip route` 核对接口，向网管确认交换机端口。多节点网卡名不同时可配置 customInterfaces |
| `nodeSelector.matchLabels.kubernetes.io/hostname: master1` | 只在匹配标签的节点配置这条物理接入。它不约束 VM 调度 | 用 `kubectl get nodes -L kubernetes.io/hostname` 核对标签。也能用管理员自定义的网关节点标签选择多台机器 |

**为什么动 eno1 可能导致 SSH 中断？** 如果 eno1 承载管理地址，Kube-OVN 接桥时会把接口上的地址和路由移到 OVS 网桥。网桥、交换机或持久化网络配置不匹配，都可能中断远程连接。首次接入应有带外控制台和回退方案。已有接入时直接复用。详见 [Kube-OVN 物理接入说明](https://kubeovn.github.io/docs/v1.17.x/en/start/underlay/)。

### [02-vlan.yaml](network-setup/02-vlan.yaml) 确定以太网帧如何交给交换机

- `metadata.name: vfip-lan-vlan` 是供下一步外部 Subnet 引用的 VLAN 资源名。
- `spec.provider: vfip-lan` 指向刚才的 **ProviderNetwork**。
- `spec.id: 0` 表示这里不额外加 VLAN 标签。交换机可以在内部把无标签流量归入某个 VLAN。若交换机要求主机发送带标签的流量，应使用管理员提供的 VLAN ID。已用 VLAN 子接口时注意避免重复打标签。

`192.168.2.71/20` 属于 `192.168.0.0/20`，`192.168.21.156/22` 属于 `192.168.20.0/22`。它们是不同 IP 子网。一个无标签二层网络可以承载多个 IP 子网，但要由实际交换机和路由配置支持。若两个网段属于不同 VLAN，同一条无标签接入无法自动连上另一个 VLAN。**IP 地址和掩码推不出 VLAN ID。**

### [03-external-subnet.yaml](network-setup/03-external-subnet.yaml) 定义真实 LAN 的可分配地址

| 字段 | 作用 |
|---|---|
| `metadata.name: vfip-lan` | 这是 **Subnet** 名，与 ProviderNetwork 恰好同名。EIP 的 externalSubnet 和 VPC 的 extraExternalSubnets 引用这里 |
| `protocol: IPv4`、`vlan: vfip-lan-vlan` | 选择 IPv4，并沿 Vlan → ProviderNetwork 找到出入口 |
| `cidrBlock: 192.168.20.0/22` | 掩码为 255.255.252.0，覆盖 192.168.20.0 到 192.168.23.255。首尾分别是网络地址与广播地址 |
| `gateway: 192.168.23.1` | 真实 LAN 的上游网关，由网管提供。与 VPC 默认路由的 nextHopIP 配套 |
| `excludeIps` | 以闭区间排除不可分配的主机地址。排除 20.1 至 21.155 和 21.158 至 23.254 后，仅留下 192.168.21.156 和 192.168.21.157 |

`excludeIps` 只约束 Kube-OVN 的地址分配。它不会更改物理 DHCP 服务器、交换机或其他设备的静态地址。两个地址都要由管理员预留。自动申请 EIP 意味着从剩余池中选取，当前 .157 预留之后只剩 .156。

### 还有一个节点标签，在 [network-setup/README.md](network-setup/README.md#external-gw) 里

`ovn.kubernetes.io/external-gw=true` 表示这台宿主节点可以承担 OVN 外部网关。这里有三件独立的事。

1. ProviderNetwork 的选择器决定在哪些节点接物理网卡。
2. external-gw 标签为外部路由端口提供网关节点候选。网关节点要有对应的物理接入。
3. VPC 的 enableExternal 和 extraExternalSubnets 表达哪台逻辑路由器需要接入哪条外网。

本例由管理员维护标签，Chart 不代设。重装、升级或重启控制器后复查。仅看 FIP Ready 无法确认交换机接入、OVN 端口绑定和来宾回程都正常。

## 3. vm-cluster，如何建立独立的虚拟网络

### [00-router-eip.yaml](vm-cluster/00-router-eip.yaml) 给路由器预留外部接口

- `kind: OvnEip` 表示向 OVN 申请地址。用途看 `spec.type`。
- `type: lrp` 的 LRP 是 Logical Router Port，即逻辑路由器端口。`v4Ip: 192.168.21.157` 给路由器自己使用，端口 MAC 由控制器生成。
- `externalSubnet: vfip-lan` 指向公共外部子网。`metadata.name: admin-lab-vpc-vfip-lan` 由 `<VPC 名>-<外部子网名>` 拼成，让控制器找到预留。改 VPC 或外部子网名时同步修改。
- 先等该对象 Ready 再建 VPC，便于确认地址已分配。复用已接好外网的 VPC 时跳过 00 和 01，保留原来的路由器端口。

### [01-vpc.yaml](vm-cluster/01-vpc.yaml) 建立逻辑路由器

| 字段 | 作用 |
|---|---|
| `metadata.name: admin-lab-vpc` | 本例独立的虚拟网络及其逻辑路由器。私网通过 spec.vpc 归入它 |
| `enableExternal: true` | 启用 VPC 外网连接。控制器的默认外网配置也会影响端口，迁移时应检查实际生成的端口 |
| `extraExternalSubnets: [vfip-lan]` | 明确接入上面建立的自定义外部子网。仅打开 enableExternal 并未指定这条 LAN |
| `staticRoutes[].policy: policyDst` | 按目的 IP 选择路由 |
| `cidr: 0.0.0.0/0`、`nextHopIP: 192.168.23.1` | 目的地址没有更具体匹配时发给物理网关。VPC 已直连的 LAN 客户端可直接交付，无需每包都绕上游网关 |

这张路由表属于 OVN 路由器。它不会替 VM 改 Linux 的默认路由，也不会自动给每台私网 VM 分配外部地址。参见 [Kube-OVN 外部网络与地址映射](https://kubeovn.github.io/docs/v1.17.x/en/vpc/ovn-eip-fip-snat/)。

### [02-network.yaml](vm-cluster/02-network.yaml) 中的三个对象

**第一个对象 Subnet** 定义 VM 所在的逻辑二层网络以及连接到路由器的网关。

| 字段 | 作用 |
|---|---|
| `name: admin-lab`、`vpc: admin-lab-vpc` | 名叫 admin-lab 的子网挂到前面的路由器。复用 VPC 时改这里的 vpc |
| `protocol: IPv4`、`cidrBlock: 10.252.0.0/24` | 该子网使用 IPv4，掩码 255.255.255.0，.0 与 .255 分别为网络地址、广播地址 |
| `gateway: 10.252.0.1` | OVN 路由器的内侧地址。两台 VM 的 GATEWAY 都要与它一致 |
| `provider: lab-net.admin.ovn` | 给 Kube-OVN 附加网络使用的标识，形式为 `<NAD 名>.<NAD 命名空间>.ovn` |
| `natOutgoing: false` | 不为整个私网打开通用出口 NAT。Master 可以另配 FIP，普通 VM 出站仍可以走 uplink |

**第二个对象 NetworkAttachmentDefinition，简称 NAD**，告诉 Multus 如何申请第二张网卡。

- `metadata.name: lab-net`、`namespace: admin` 对应 VM 里的 `networkName: lab-net`。没有显式命名空间时按当前 VM 所在命名空间解析。
- `spec.config` 是一段 JSON。其 `cniVersion: 0.3.1` 是 CNI 配置使用的接口规范版本。`type: kube-ovn` 指定实际执行网络配置的 CNI 插件。
- `provider: lab-net.admin.ovn` 与私网 Subnet 对应。`server_socket` 是宿主机上 CNI 插件与 Kube-OVN 守护进程通信的 Unix 套接字，来宾 VM 不访问这个路径。

**两个 provider 的含义不同。** Vlan 的 provider 指物理网络，私网 Subnet 和 NAD 的 provider 用来匹配附加网络。Multus 负责调用插件，Kube-OVN 创建逻辑网络端口并分配私网地址，KubeVirt 再把网络交给来宾。详见 [Kube-OVN 多网卡说明](https://kubeovn.github.io/docs/v1.17.x/en/advance/multi-nic/)。

**第三个对象 Service** 让 Worker 在子集群还未建好时就能找到 Master。

- `name: lab-join`、`namespace: admin` 组成宿主 DNS 名 `lab-join.admin.svc.cluster.local`。后缀取宿主集群 DNS 域。
- `selector.kubevirt.io/domain: lab-master` 匹配 Master 的 virt-launcher Pod 标签。它选的是 Pod，检查时用 EndpointSlice 核对真实后端。
- 省略 type、protocol、targetPort 时，这里是 ClusterIP、TCP、8080。宿主 DNS 返回 Service 的虚拟 IP，Service 转发到后端 Pod 的 8080，再由 KubeVirt 交给 Master 的 uplink。
- 这条 Service 只提供入群信息。子集群的 API 地址在 HTTP 返回的 JSON 中，Worker 后续走另一条路。参见 [Kubernetes Service DNS](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/)。

## 4. [03-master.yaml](vm-cluster/03-master.yaml) 和 [04-worker.yaml](vm-cluster/04-worker.yaml) 的双网卡

同一张网卡出现好几次，是因为宿主集群、虚拟化层和来宾操作系统各自需要知道不同信息。

| 配置位置 | 第一张网卡 | 第二张网卡 |
|---|---|---|
| `template.spec.networks`，网络从哪里来 | `podnet` 对应 `pod: {}`，复用 launcher Pod 的主网络 | `private` 对应 `multus.networkName: lab-net`，申请附加网络 |
| `domain.devices.interfaces`，如何交给来宾 | `name: podnet` 和 `masquerade: {}`。KubeVirt 用 NAT 将来宾接到 Pod 主网络 | `name: private` 和 `bridge: {}`。把 Pod 的附加网络桥接给来宾 |
| `cloudInitNoCloud.networkData`，来宾如何识别 | 按 MAC 匹配，命名为 `uplink` | 按 MAC 匹配，命名为 `ovn0` |
| 地址与路由 | DHCP 获取来宾地址、默认路由、DNS。来宾地址通常与 Pod IP 不同 | DHCP 获取 OVN 私网地址和前缀，在主表保留直连路由 |
| 主要用途 | 宿主 Service、DNS、普通出站 | 私网互通、节点 IP、子集群 API、Calico、FIP 回包 |

第二张网卡的 bridge 位于 VM 接入这一侧，桥接到 Kube-OVN 的私网。宿主机的 br-vfip-lan 位于物理出口。VM 的网卡不会因此直接拿到 eno1 上的 LAN 地址。KubeVirt 的 masquerade 接口没有配置 ports 白名单，本例的 8080 可以经 Pod 转入。详见 [KubeVirt 网卡绑定方式](https://kubevirt.io/user-guide/network/interfaces_and_networks/)。

### 为什么固定 MAC，却没有填写私网 IP

| VM | uplink 的 MAC | ovn0 的 MAC |
|---|---|---|
| lab-master | `02:4a:7c:37:5e:01` | `02:4a:7c:37:5e:02` |
| lab-worker01 | `02:4b:95:dc:bc:01` | `02:4b:95:dc:bc:02` |

- `networks[].name` 与 `interfaces[].name` 一一对应。每张网卡的 `macAddress` 必须与来宾 `match.macaddress` 相同，`set-name` 让脚本可以稳定访问 uplink 和 ovn0。
- 第二张还要匹配 `template.metadata.annotations` 里的 `lab-net.admin.ovn.kubernetes.io/mac_address`。它指定 Kube-OVN 这一端的 MAC。复制 VM 时为新网卡生成不重复的 MAC，三处一起改。
- YAML 没有固定 `ip_address` 注解。Kube-OVN 从私网池分配地址，来宾用 `dhcp4: true` 获得配置。MAC 用来识别网卡，IP 用来定位网络上的通信端点。
- `version: 2` 是来宾网络配置格式。ovn0 上 `use-routes: false` 避免 DHCP 下发的路由争抢默认出口，`use-dns: false` 保留 uplink 一侧的宿主 DNS。内核仍可根据网卡地址和前缀建立同网段直连路由。
- `hostname` 显式设置来宾主机名，便于识别子集群节点。`kubevirt.io/domain` 标签供宿主 Service 选后端。主机名本身无法让 Worker 自动解析出 Master 的私网 IP。
- Chart 的 `func.ENABLE_KEEP_VM_IP: true` 用于保留 VM 地址分配，便于使用稳定的 IP 资源名。删除 VM 再创建仍应核对实际分配。已初始化控制平面的证书、etcd 和 kubeconfig 可能保存旧地址，不能假设改 IP 后自动恢复。

### 宿主 Chart 的哪些设置影响这个例子

见 [values.yaml](../values.yaml)。`multus.enabled` 和 `kube-ovn.enabled` 控制本包是否部署相应组件。这个双网卡例子需要集群具备两者的能力。若集群已有组件，应先检查版本、CNI 配置与参数，避免重复部署。

- `NON_PRIMARY_CNI: true` 及独立的 `CNI_CONF_DIR` 使本方案保留宿主主 CNI。这里的 Kube-OVN 主要负责附加网络。宿主原生使用 Kube-OVN 的集群应按现有部署核对。
- `NETWORK_TYPE`、`TUNNEL_TYPE` 取 geneve，负责宿主节点间的 OVN 隧道。`IFACE` 为空表示自动选择隧道接口，和物理 LAN 出口 `defaultInterface` 是两项设置。
- `ENABLE_EIP_SNAT: true` 是宿主 Kube-OVN 的相关功能开关。具体地址和映射仍由 00、05、06 创建。本例使用 OvnEip、OvnFip，无需为这条 FIP 另建 VpcNatGateway Pod。
- Chart 的 `ipv4.POD_CIDR: 10.248.0.0/16` 是宿主 Kube-OVN 默认子网配置，`JOIN_CIDR: 100.64.0.0/16` 供宿主 OVN 节点互联使用。这里的 join 与 kubeadm join 无关。`SVC_CIDR` 要匹配实际宿主 Service 网段。三者都不能直接当作子集群的地址配置。

## 5. [bootstrap.py](../files/vm-cluster/bootstrap.py) 怎样决定流量走哪张网卡

cloud-init 写入每台 VM 的 `/etc/vm-cluster/cluster.env`，再从 `vm-cluster-bootstrap` 配置盘安装脚本和 [systemd 服务](../files/vm-cluster/vm-cluster.service)。服务在开机时读取参数，识别 ovn0 的实际 IPv4 地址和前缀，重建策略路由。它假定每台 VM 的 ovn0 只有一个预期的 IPv4 地址。清单或 ConfigMap 的后续变化不会直接改写旧系统盘中的脚本和参数。

### 一次 SSH 为什么需要两张路由表

假设 LAN 客户端是 `192.168.21.50`。它连接 .156，OVN 把目的地址换为 Master 的 .10。Master 收到的报文目的地址是 10.252.0.10，回复时源地址也就是 10.252.0.10。只靠普通默认路由，回复可能从 uplink 发走，无法经过原来的 OVN NAT。客户端也就收不到它所期待的 .156 的回复。

Linux 可以先按规则选择一张路由表，再在表中按目的 IP 找路。这个功能叫**策略路由**。脚本在主路由表之外使用 200 号表，数字 200 是本方案的约定。以下是上述示例 IP 对应的预期内容，供理解，脚本已经负责配置。

```text
规则 priority 200    from 10.252.0.10 lookup 200

表 200
10.252.0.0/24          dev ovn0
throw 10.230.0.0/16
throw 10.231.0.0/16
default                via 10.252.0.1 dev ovn0
```

| 配置 | 实际效果 |
|---|---|
| `from 10.252.0.10 lookup 200` | 源地址已经是本机 ovn0 地址的流量优先查表 200。匹配的是源 IP，任何程序显式绑定该源 IP 都受影响。优先级数值越小越先检查，系统本地路由通常更早 |
| `10.252.0.0/24 dev ovn0` | 发往同网段的 Worker 直接走私网，也为到达网关提供直连路径。地址前缀从实际 ovn0 读取 |
| `default via 10.252.0.1` | 表中无更具体匹配时，交回 OVN 路由器。这样无需逐个写死外部客户端的 LAN 网段 |
| `throw 10.230.0.0/16` | 目的为子集群 Pod 时结束本表查找，让后续规则继续处理，通常交给主表中的 Calico 路由 |
| `throw 10.231.0.0/16` | 目的为子集群 Service 时同样避免被表 200 的默认路由接走。Service 的实际转发依靠子集群的 Service 数据面，地址经转换后也可能再查路由 |

`throw` 表示跳出当前表继续查找，不会直接把报文丢弃。没有预先绑定源 IP 的普通新连接一般按主表选路。发往 Worker 私网地址时有更具体的直连路由，所以即使主表默认出口是 uplink，也能走 ovn0。参见 [Linux 路由表说明](https://man7.org/linux/man-pages/man8/ip-route.8.html)。

### 其他内核和节点配置

- `net.ipv4.ip_forward=1` 允许内核在接口之间转发 IPv4，子集群 Pod 需要节点转发能力。
- `net.ipv4.conf.all.rp_filter=0` 与 `net.ipv4.conf.ovn0.rp_filter=2` 配合。反向路径检查用于判断报文来源是否合理。严格模式可能因最佳反向路径在另一张网卡而拒收，宽松模式只要求来源经某条路由可达。内核取 all 与接口设置的较大值，uplink 还要看它自己的参数。详见 [Linux 内核说明](https://docs.kernel.org/networking/ip-sysctl.html)。
- `KUBELET_EXTRA_ARGS=--node-ip=<ovn0 的实际 IP>` 使 kubelet 用私网地址注册节点。双网卡环境下若选到 masquerade 的来宾地址，其他 VM 可能无法直连它。
- `GATEWAY=10.252.0.1` 仍是显式传入的参数。改私网时，更新 Subnet 的 gateway 和 Master、Worker 的 GATEWAY。表号与优先级 200 应避开黄金镜像中已有的网络策略。

## 6. 两台 VM 同时开机，Worker 怎样找到 Master

```text
Worker uplink ── DNS 查询 ──► 宿主 DNS，得到 lab-join 的 ClusterIP
Worker uplink ── HTTP 8080 ► 宿主 Service → Master Pod → Master uplink
Worker         ◄──────────── apiServer、token、caCertHash
Worker ovn0   ── HTTPS 6443 ► Master ovn0，执行 kubeadm join
```

1. `ROLE=master` 触发 kubeadm init。脚本将 `--apiserver-advertise-address` 设为 Master 的私网 IP，把 `POD_CIDR` 和 `SERVICE_CIDR` 传给 kubeadm。API 就绪并提交 Calico 清单后，HTTP 服务绑定在 uplink 的地址和 8080 端口。此时 Calico Pod 仍可能在启动。
2. `ROLE=worker` 读取 `JOIN_URL=http://lab-join.admin.svc.cluster.local:8080/worker-join.json`。连接超时时间为 10 秒，发生网络错误后等 5 秒重试。初始化先后顺序无需人工控制。
3. Master 按需创建有效期 2 小时的 token，缓存 1 小时后在下次请求时刷新。Worker 检查返回的 API 地址属于本机 OVN 私网且端口为 6443，再带 token 和 CA 公钥哈希入群。因此当前脚本要求各节点在同一 IPv4 私网。
4. `lab-join` 的 DNS 查询得到的是宿主 Service 地址，Master 的真实私网 IP 来自 JSON。修改集群名时要一起改 Service 名、selector、Master 标签及 Worker 的 JOIN_URL。多集群共用 admin 时不能让两个 Master 匹配同一 Service。
5. 通过 EIP 登录 Master 后，kubectl 使用其本机 kubeconfig 访问私网 API，无需为此把 EIP 加入 API 证书 SAN。若外部客户端直接访问 `https://EIP:6443`，还要单独处理证书、访问控制和可达性。

**边界**。示例使用无鉴权明文 HTTP 分发入群信息，持有可访问路径的其他工作负载也可能取得 token。只适用于可信测试环境。调试时检查 DNS 和端口即可，避免打印或转发 JSON 中的凭证。

### 子集群为什么还要装 Calico

宿主的 Kube-OVN 负责让 VM 互通。子集群自己的 Pod 仍需要 CNI 创建网卡、分配 Pod 地址并建立跨节点的通信路径。

| 参数 | 作用 |
|---|---|
| `POD_CIDR=10.230.0.0/16` | 子集群 Pod 使用的地址池。kubeadm、Calico 的 CALICO_IPV4POOL_CIDR 和策略路由例外要保持一致 |
| `SERVICE_CIDR=10.231.0.0/16` | 子集群 ClusterIP 的分配范围。宿主的 lab-join 不在这个池中 |
| `CALICO_VERSION=v3.33.0` | 选择黄金镜像中对应版本的离线安装清单 |
| `IP_AUTODETECTION_METHOD=interface=ovn0` | Calico 使用私网接口识别节点地址，与 kubelet 和 API 的选择保持一致 |
| `CALICO_IPV4POOL_IPIP=Never`、`CALICO_IPV4POOL_VXLAN=Always` | 禁用 IP-in-IP，通过 VXLAN 封装跨节点的 Pod 报文。节点私网须能通过相应流量，通常是 UDP 4789 |
| `veth_mtu = ovn0 的 MTU - 50` | MTU 表示一次能传输的最大 IP 包大小。IPv4 VXLAN 需要额外 50 字节。若 ovn0 是 1400，则此处设置 1350。按实际接口计算，避免嵌套封装后大包超过路径上限 |

宿主跨物理节点可用 Geneve，来宾内跨子集群节点再用 VXLAN。两层各自负责一段。若小包正常、大包卡顿，检查整条路径的实际最小 MTU。参见 [Calico MTU 说明](https://docs.tigera.io/calico/latest/networking/configuring/mtu)。

## 7. 可选 EIP 和 FIP，LAN 如何访问 Master

### [optional/05-eip.yaml](vm-cluster/optional/05-eip.yaml) 申请可映射地址

`metadata.name: admin-lab-master` 是地址资源名。`type: nat` 表示该地址用于地址转换。`externalSubnet: vfip-lan` 决定从哪个 LAN 取地址。当前 `v4Ip` 被注释，控制器从池中自动申请。若指定 .156，需要事先确认它在允许范围内并且空闲。复用未绑定的 NAT EIP 时跳过 05，并让 06 指向该对象。

### [optional/06-fip.yaml](vm-cluster/optional/06-fip.yaml) 建立一对一映射

| 字段 | 作用 |
|---|---|
| `kind: OvnFip`、`name: admin-lab-master` | 一条映射规则。它与 OvnEip 是两种资源，所以能同名。FIP 不消耗第三个 LAN 地址 |
| `type: centralized` | 本例通过集中式外网网关节点处理映射，VM 无需直接连接物理网卡 |
| `ovnEip: admin-lab-master` | 填写 05 的资源名。更换 EIP 时更新引用 |
| `ipName: lab-master.admin.lab-net.admin.ovn` | 引用 Kube-OVN 的 IP 对象。依次是 VM 名、VM 命名空间、NAD 名、NAD 命名空间和 ovn 后缀。两个 admin 分别表示 VM 和 NAD 的命名空间。用 `kubectl get ips` 核实实际对象名 |

私网地址自动分配后，控制器从 IP 对象找到 Master 的地址和所属子网，进而配置逻辑路由器的 `dnat_and_snat` 规则。EIP 经由外部 Subnet → Vlan → ProviderNetwork 间接关联 eno1，不用在宿主或来宾执行 ip addr add。

### 从 SSH 的角度看地址变化

| 位置 | 源 IP | 目的 IP |
|---|---|---|
| LAN 客户端发起连接 | 192.168.21.50 | 192.168.21.156 |
| OVN 把目的地址换成 Master 私网地址，称为 DNAT | 192.168.21.50 | 10.252.0.10 |
| Master 通过表 200 发出回复 | 10.252.0.10 | 192.168.21.50 |
| OVN 将回复的源地址还原为 EIP | 192.168.21.156 | 192.168.21.50 |

同一 LAN 的客户端先通过 ARP 查询谁接收发往 .156 的以太网帧，OVN 的外网路径需要能作出响应。跨网段的客户端先把流量交给自己的网关，上游必须知道如何到达该 LAN。上表示例假设上游没有再做 NAT。

**为什么 .157 没出现在表中？** .157 是路由器对外接口本身的地址，转发别人的报文时无需把每个包的源或目的都改成自己的接口地址。路由器参与转发和 NAT，客户端仍然只连接 .156。FIP 是整 IP 的一对一映射，不能理解为只开放了 SSH 端口。来宾监听地址、防火墙和上游访问策略决定其他服务能否访问。

- 只要子集群内部互通，可以跳过 05 和 06。原样执行 00、01 仍然会占用 .157。若要完全不接物理外网，需要另用纯私网 VPC，并去掉外部端口和外部静态路由。
- 同一 VPC 接同一外部子网时，多个 VM 可以共用路由器端口。若两台 VM 都需独立 FIP，合计要三个 LAN 地址。两个独立 VPC 各带一个 FIP，本例需要四个地址。
- 当前池只够一个路由器端口和一个 NAT EIP。两个示例同时使用时，可以共享已有 VPC 及其 .157，但不能将 .156 同时一对一映射到两台 VM。复用资源时，清理需保留其他使用方仍依赖的对象。

## 8. 怎样验证自己的理解

以下只读命令在相应资源创建后使用。把示例 IP 换成实际值。命令按所在环境分组，避免把宿主 Kubernetes 和子集群的输出混在一起。

### 宿主集群管理机

```bash
kubectl get nodes -L ovn.kubernetes.io/external-gw
kubectl get provider-networks,vlans,subnets,vpcs -o wide
kubectl get ovn-eips,ovn-fips,ips -o wide
kubectl -n admin get network-attachment-definition lab-net -o yaml
kubectl -n admin get svc lab-join
kubectl -n admin get pods -l kubevirt.io/domain=lab-master -o wide
kubectl -n admin get endpointslice -l kubernetes.io/service-name=lab-join -o wide
kubectl -n kube-system exec deploy/ovn-central -c ovn-central -- ovn-nbctl show admin-lab-vpc
kubectl -n kube-system exec deploy/ovn-central -c ovn-central -- ovn-nbctl lr-route-list admin-lab-vpc
```

预期私网端口为 10.252.0.1/24，外部端口为 192.168.21.157/22，默认路由下一跳为 192.168.23.1。已启用 FIP 时，还应有 .156 与 Master 实际私网 IP 的 dnat_and_snat 映射。Service 后端应对应 Master 的 launcher Pod。若复用 VPC，替换命令中的 VPC 名。

### 两台 VM 内

```bash
ip -br -4 addr
ip -4 route
ip -4 rule
ip -4 route show table 200
ip link show ovn0
journalctl -u vm-cluster -b --no-pager -n 30
```

在 Master 内用下面两条命令比较选路。第一条只给目的地址，第二条模拟回复 SSH 时已经有明确源地址的情况。示例中的 .10 必须是这台 Master 的实际私网 IP。

```bash
ip route get 192.168.21.50
ip route get 192.168.21.50 from 10.252.0.10
```

在当前默认配置下第一条通常走 uplink，第二条预期出现 `via 10.252.0.1 dev ovn0`。这是查路结果，不发送实际数据包，也不证明物理 LAN 已连通。

### Worker 内

```bash
getent hosts lab-join.admin.svc.cluster.local
ip route get 10.252.0.10
```

第一条应返回宿主 Service 的 ClusterIP。第二条应经 ovn0 直达 Master。若 DNS 正常但取不到入群信息，继续检查 EndpointSlice 和 Master 的 8080 监听。若取到信息却无法入群，转查 6443、私网连通与 kubeadm 日志。

### Master 内

```bash
ss -lnt | grep -E ':(22|8080|6443) '
kubectl get nodes -o wide
kubectl get pods -A -o wide
kubectl get --raw=/readyz
```

检查 sshd 是否监听私网或所有地址，8080 是否监听 uplink，API 是否就绪。两台节点的 InternalIP 应来自 10.252.0.0/24。普通子集群 Pod 预期使用 10.230.0.0/16，hostNetwork Pod 可以显示节点地址。

## 9. 迁移到其他环境，哪些字段必须联动

| 变化 | 参数来源 | 要核对的地方 |
|---|---|---|
| 更换物理节点、网卡、VLAN | 管理员给出的网络拓扑、节点标签、交换机端口配置 | network-setup 的 01、02，网关标签。隧道接口单独确认 |
| 更换外网地址池或网关 | LAN 的 IP 地址管理记录及 DHCP 排除清单 | 公共 03 的 CIDR、gateway 和 excludeIps，集群 00 的 v4Ip、01 的 nextHopIP、05 中可选的 v4Ip |
| 更改外部 Subnet 名 | 宿主集群已有网络资源 | 00 的名称与 externalSubnet、01 的 extraExternalSubnets、05 的 externalSubnet |
| 复用现有外接 VPC | 核对外部端口、路由、网关节点、可用私网范围 | 跳过 00、01，修改 02 的 spec.vpc，清理保留已有 VPC 和路由器地址 |
| 更换 VM 私网 | 避开宿主节点、Pod、Service、OVN 内部网段、来宾主网卡网络、需要访问的其他网络和子集群网段 | 02 的 cidrBlock、gateway，03 与 04 的 GATEWAY。由脚本读取 VM 私网 IP 和前缀 |
| 更换子集群地址段 | 创建前统一规划，避开已有可达网络 | 03、04 的 POD_CIDR 和 SERVICE_CIDR。已初始化集群改地址段涉及迁移 |
| 修改 VM、NAD、命名空间或 Service | 项目和集群标识 | 02 的 provider、NAD、Service 和 selector，03、04 的 MAC、标签、注解、networkName、JOIN_URL，06 的 ipName。公共 ConfigMap 仍需与 VM 同命名空间 |
| 只想更换映射目标 | 从 kubectl get ips 确认目标私网 IP 对象和 VPC | 核对 06 的 ipName 和 05 的 EIP 归属。先解除旧映射，再绑定目标 |

**开发时可以把输入分三层。** 管理员登记物理网络、网关节点和可用地址池。创建集群时选择 VPC、私网和子集群地址段。创建节点时生成唯一名称与 MAC，按角色写入参数。控制器分配私网 IP 后再按实际 IP 对象绑定可选 EIP，用户无需手填节点 IP。
