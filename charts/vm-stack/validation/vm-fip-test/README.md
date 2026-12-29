# KubeVirt 虚拟机与 Kube-OVN 浮动 IP

从黄金镜像创建一台双网卡 VM，通过独立的 LAN 地址访问它。所有命令都在本目录执行。服务器目录为 `/root/guojy/vm-fip-test`，本地目录为 `validation/vm-fip-test`。

## 测试前注意事项

**创建 VPC 前，先确认外网网关节点的 `ovn.kubernetes.io/external-gw` 标签为 `true`。** Chart 不设置该标签。重装、升级或重启 Kube-OVN Controller 后，固定和动态 IP 示例都要[重新检查外网网关](../network-setup/README.md#external-gw)。即使 EIP 和 FIP 显示 Ready，也要确认 VPC 已接入外网。

| 要做的事 | 从哪里开始 |
|---|---|
| **VM 私网 IP 自动分配，EIP 指定或自动分配** | [选择示例和测试步骤](examples/README.md) |
| 在现有环境验证访问 | [检查 VM 与登录](#login) |
| 用现有网络创建或重建 VM | [日常测试](#daily) |
| 在新集群搭建网络、配置克隆权限 | [环境准备](setup/README.md) |
| 更换地址、镜像或新增 VM | [开发与复用](DEVELOPMENT.md) |

```text
LAN 客户端 → 192.168.21.156（EIP）→ OvnFip → 10.251.0.11（VM 私网）
VPC 路由器 → 192.168.21.157（外部端口）→ 192.168.23.1（物理网关）
```

根目录示例固定两个地址。动态场景只使用选中的示例目录，三个场景共用 `setup/`，当前地址池只能同时运行一个对外映射。

`.156` 是供客户端访问的 EIP。FIP 将它映射到一个私网 IP。`.157` 属于 VPC 路由器，同一个 VPC 接入同一个外部子网的多台 VM 可共用这个端口。每增加一个对外映射，再预留一个独立的 EIP。

<a id="daily"></a>
## 日常测试（固定私网 IP 和固定 EIP）

前提是共享网络和黄金镜像已经就绪。测试目录包含不同阶段的清单，请按文件操作，避免递归应用。物理网卡和外部子网由管理员在 [network-setup](../network-setup/README.md) 中统一配置。

### 1. 预览并检查现有资源

```bash
kubectl config current-context
kubectl -n default get pvc ubuntu-k8s-golden
kubectl -n vm-fip-test get vm,vmi,dv,pvc
kubectl get ovn-eip -o wide
kubectl kustomize .
kubectl apply --dry-run=server -k . -o name
```

根目录的 `kustomization.yaml` 只组合 `03-eip.yaml`、`04-vm.yaml` 和 `05-fip.yaml`。预检不会创建资源。已有 VM 只需验证时直接进入[登录步骤](#login)。

### 2. 创建 VM 并绑定地址

新建环境先按[准备步骤](setup/README.md)完成 VPC 和私网配置。已有环境中，确认 `vfip-eno1-eip` 属于本例后，可按需单独申请或复用。

```bash
kubectl apply -f 03-eip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true ovn-eip/vfip-eno1-eip --timeout=120s
kubectl apply -f 04-vm.yaml
kubectl -n vm-fip-test wait --for=condition=Ready vm/vfip-lan-vm --timeout=10m
kubectl -n vm-fip-test get dv favorite-clone
```

确认克隆成功并核对来宾允许访问的服务。FIP 会做一对一地址映射，请用来宾防火墙或上游策略限制暴露范围。

```bash
kubectl apply -f 05-fip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true ovn-fip/vfip-eno1-map --timeout=120s
kubectl get ovn-fip vfip-eno1-map -o wide
```

<a id="login"></a>
## 检查 VM 与登录

```bash
kubectl -n vm-fip-test get vmi vfip-lan-vm -o wide
kubectl get ovn-fip vfip-eno1-map -o wide
kubectl -n vm-fip-test logs -l kubevirt.io/domain=vfip-lan-vm -c guest-console-log --tail=-1 | grep -E 'Cloud-init .*finished at|SHA256:.*ED25519'
```

| 检查点 | 预期 |
|---|---|
| VMI | Running，主网络 IP 可变化 |
| OvnFip | READY 为 true，V4EIP 为 192.168.21.156，V4IP 为 10.251.0.11 |
| 当前 Ubuntu 镜像 | 控制台出现 cloud-init 完成信息和 ED25519 主机指纹 |
| 登录后 | `hostname` 返回 `vfip-lan-vm`，`ip -br -4 address` 显示 `10.251.0.11/24` |

在有 kubectl 权限的管理机上重复重建时，建议按 VM UID 保存 SSH 身份。新 VM 首次连接时，对照上面可信控制台的指纹，匹配后再接受。使用黄金镜像原有账号和密码。

```bash
ssh -o StrictHostKeyChecking=ask -o HostKeyAlgorithms=ssh-ed25519 -o HostKeyAlias="$(kubectl -n vm-fip-test get vm vfip-lan-vm -o jsonpath='{.metadata.uid}')" root@192.168.21.156
```

普通 LAN 客户端可直接使用 `ssh root@192.168.21.156`。新克隆有独立的 SSH 主机身份，复用 IP 时须先核对该客户端保存的指纹。模板只配置主机名和网络，不写入密码、私钥或登录公钥。

### 可选的 Pod 网络检查

`checks/06-probe.yaml` 从普通 Pod 发起三次 ICMP 请求。只在集群主网络具备往返路由且允许 ICMP 时使用。重测时先清理上一个同名测试 Pod。

```bash
kubectl delete -f checks/06-probe.yaml --ignore-not-found
kubectl create -f checks/06-probe.yaml
kubectl -n vm-fip-test logs -f vfip-lan-icmp-check
kubectl -n vm-fip-test get pod vfip-lan-icmp-check
```

预期为 `0% packet loss` 和 `Completed`。SSH 登录单独验收。

## 解绑、重建和清理

只解绑时执行 `kubectl delete -f 05-fip.yaml`。VM、系统盘和 EIP 都保留。用 `kubectl apply -f 05-fip.yaml` 重新绑定。

**重建会删除当前系统盘及其中的数据。** 先备份需要保留的内容。以下步骤保留 EIP 和共享网络，先解绑以避免将流量发往已释放的私网地址。

```bash
kubectl delete -f 05-fip.yaml --ignore-not-found
kubectl delete -f 04-vm.yaml --cascade=foreground --wait=true
kubectl -n vm-fip-test get dv/favorite-clone pvc/favorite-clone --ignore-not-found
```

最后一条没有输出后，从创建 VM 的步骤重建并绑定。若要结束测试且无需再保留 EIP，执行 `kubectl delete -f 03-eip.yaml`。用 `kubectl delete -f checks/06-probe.yaml --ignore-not-found` 清理可选探测。共享命名空间内可能还有其他 VM，日常清理保留命名空间和 `setup/` 中的资源。切换独立 VPC 时按[网络清理步骤](setup/README.md#cleanup)释放路由器地址。
