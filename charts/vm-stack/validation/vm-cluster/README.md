# 创建双节点 Kubernetes 集群

在本目录执行。所有节点在 `admin`，共用主 Chart 发布的 `vm-cluster-bootstrap`。VM 通过 cloud-init 写入自己的参数，无需另建 ConfigMap 或手动运行脚本。

## 前提

- 宿主集群已安装 vm-stack，开启 `vmCluster.bootstrap.enabled` 和 Kube-OVN 的 `--keep-vm-ip=true`。跨命名空间克隆需有 CDI 克隆权限。
- 先按[公共外网说明](../network-setup/README.md)配置或核对外网、网关节点标签和可用地址。确认私网、Pod、Service 网段互不冲突。
- 示例使用 CDI DataSource `default/ubuntu-k8s-2404` 和 `nfs-storage`。Ubuntu 24.04 镜像需含 cloud-init、systemd、Python 3、PyYAML、containerd、kubeadm、kubelet、kubectl、离线镜像及 `/opt/k8s-assets/calico-v3.33.0/calico.yaml`。Kubernetes 版本取自 kubeadm。

## 准备 CDI 镜像

两台 VM 的 `dataVolumeTemplates[].spec.sourceRef` 共用 `default/ubuntu-k8s-2404`，在 `admin` 中分别克隆出 `lab-master-disk` 和 `lab-worker01-disk`。镜像清单均在本目录的 `cdi/` 中。先确认上下文，已有资源时核对来源，避免覆盖其他集群共用的镜像。

```bash
kubectl config current-context
kubectl -n default get dv ubuntu-k8s-2404-136 --ignore-not-found -o custom-columns='NAME:.metadata.name,IMAGE:.spec.source.registry.url,PHASE:.status.phase'
kubectl -n default get pvc ubuntu-k8s-2404-136 --ignore-not-found
kubectl -n default get datasource.cdi.kubevirt.io ubuntu-k8s-2404 --ignore-not-found -o yaml
```

**导入黄金盘。** 仅当同名 DV 和 PVC 均不存在时创建 [DataVolume](cdi/01-import.yaml)。它按摘要拉取 `guojianyu/ubuntu-k8s:24.04-1.36`。若已有目标版本，跳过创建并检查状态。

```bash
kubectl create -f cdi/01-import.yaml
```

```bash
kubectl -n default wait --for=jsonpath='{.status.phase}'=Succeeded dv/ubuntu-k8s-2404-136 --timeout=60m
kubectl -n default wait --for=jsonpath='{.status.phase}'=Bound pvc/ubuntu-k8s-2404-136 --timeout=2m
```

**发布镜像。** 仅在缺少 [DataSource](cdi/02-datasource.yaml) 时创建。已有同名入口时，确认它指向 `default/ubuntu-k8s-2404-136`，再继续验证。若指向其他版本，请另取 DataSource 名称并同步修改两台 VM 的 `sourceRef.name` 和下方命令。

```bash
kubectl create -f cdi/02-datasource.yaml
```

```bash
kubectl -n default wait --for=jsonpath='{.status.source.pvc.name}'=ubuntu-k8s-2404-136 datasource.cdi.kubevirt.io/ubuntu-k8s-2404 --timeout=2m
kubectl -n default wait --for=condition=Ready datasource.cdi.kubevirt.io/ubuntu-k8s-2404 --timeout=2m
```

两台 VM 均申请 75Gi，与镜像 DV 的请求值相同。DataSource 注解中的 90Gi 是建议值，不会自动覆盖模板。切换镜像只影响新克隆，已存在的同名系统盘不会重新克隆。验证新镜像前，请确认测试节点和系统盘名称未占用。

## 选择 VPC

默认新建 `admin-lab-vpc`，私网为 `10.252.0.0/24`。外部端口预留 `192.168.21.157`，Master 的浮动 IP 可选。**默认池只有两个地址，若已有 VPC 占用 .157，请复用该 VPC 或先扩池并修改路由端口地址。**

```bash
kubectl get vpc,ovn-eip,ovn-fip -o wide
kubectl get nodes -L ovn.kubernetes.io/external-gw
```

新建时确认网关标签为 `true` 且地址空闲，再依次执行。等待超时先检查网关标签和外部子网，暂停后续操作。

```bash
kubectl apply -f 00-router-eip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true ovn-eip/admin-lab-vpc-vfip-lan --timeout=120s
kubectl apply -f 01-vpc.yaml
kubectl wait --for=jsonpath='{.status.enableExternal}'=true vpc/admin-lab-vpc --timeout=120s
kubectl wait --for=jsonpath='{.status.extraExternalSubnets[0]}'=vfip-lan vpc/admin-lab-vpc --timeout=120s
```

**复用已有 VPC** 时跳过 00、01，将 `02-network.yaml` 的 `spec.vpc` 改为现有 VPC 名，例如 `vfip-lan-vpc`。确认其已接入目标外网，允许使用本私网，且网段无冲突。

## 创建与验证

```bash
kubectl -n admin get configmap vm-cluster-bootstrap
kubectl apply -f 02-network.yaml
kubectl -n admin get vm,dv,pvc
```

确认网络和镜像均已就绪后创建节点。两块系统盘应分别达到 Succeeded，PVC 应绑定到不同的 PV。克隆失败时查看 `kubectl -n admin describe dv lab-master-disk` 或 `lab-worker01-disk` 的事件，核对 DataSource 和跨命名空间克隆权限。

```bash
kubectl apply -f 03-master.yaml -f 04-worker.yaml
kubectl -n admin get vm,dv
kubectl -n admin wait --for=create dv/lab-master-disk dv/lab-worker01-disk --timeout=2m
kubectl -n admin wait --for=jsonpath='{.status.phase}'=Succeeded dv/lab-master-disk dv/lab-worker01-disk --timeout=60m
kubectl -n admin get pvc lab-master-disk lab-worker01-disk -o wide
kubectl -n admin get vmi -o wide
kubectl get ips
```

两台 VMI 均 Ready 后登录 Master。

```bash
virtctl ssh root@vm/lab-master -n admin
```

两台 VM 可同时启动。进入 Master 后检查节点均为 Ready、系统 Pod 全部就绪、API 返回 ok。启动进度可在任一节点用 `journalctl -u vm-cluster -b` 查看。

```bash
kubectl get nodes -o wide
kubectl get pods -A
kubectl get --raw=/readyz
```

## 可选的浮动 IP

确认外网池有空闲地址。05 默认自动分配，也可指定空闲的 `v4Ip`。复用未绑定的 NAT EIP 时跳过 05，修改 06 的 `ovnEip`。06 的 `ipName` 应与 Master 在 `kubectl get ips` 中的对象名一致。

```bash
kubectl apply -f optional/05-eip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true -f optional/05-eip.yaml --timeout=120s
kubectl apply -f optional/06-fip.yaml
kubectl wait --for=jsonpath='{.status.ready}'=true -f optional/06-fip.yaml --timeout=120s
kubectl get ovn-eips,ovn-fips
```

FIP 就绪后用黄金镜像账号 SSH 登录 EIP，在 Master 内运行 kubectl。API Server 证书无须加入 EIP。

## Go 接口参数

| 输入 | 生成位置 |
| --- | --- |
| 集群名、VPC、私网 | 00、01 预留路由器地址并创建 VPC，02 创建专属 Subnet、NAD、Service。多集群时替换 lab 前缀，保证节点名、磁盘、MAC、网络和 Service 唯一。NAD 的 provider 为 `<NAD>.admin.ovn`，与 Subnet 和 VM 注解对应。 |
| 系统镜像 | 将目录中的 DataSource 命名空间和名称填入两台 VM 的 `spec.dataVolumeTemplates[].spec.sourceRef.namespace` 和 `name`，`kind` 固定为 `DataSource`。 |
| 节点 | 03、04 设置名称、磁盘、CPU 和内存。两张网卡各用独立 MAC，同步填入接口、networkData 和私网 MAC 注解。扩容可复制 04 并替换节点名、盘名与 MAC。 |
| 两种角色 | 在 `cloudInitNoCloud.userData.write_files` 生成 `/etc/vm-cluster/cluster.env`，按节点填写 `ROLE`，`GATEWAY` 取 02 的私网网关，`POD_CIDR` 和 `SERVICE_CIDR` 为子集群网段。 |
| Master | `CALICO_VERSION` 与镜像内离线清单目录对应。 |
| Worker | `JOIN_URL` 按入群 Service 名、命名空间和宿主 DNS 域生成。不要填写 Master IP。 |

公共盘只含 `install.sh`、`bootstrap.py` 和 `vm-cluster.service`。首次开机时脚本复制到系统盘。重启时 systemd 重新读取本机参数并恢复路由。更新 ConfigMap 或 VM 的 userData 不会自动重置已初始化的系统盘。

- `uplink` 保留默认路由和宿主 DNS。Worker 等待入群 Service。Master 初始化后通过 HTTP 提供私网地址、临时 token 和 CA 哈希，仅适用于可信测试环境。
- `ovn0` 通过 DHCP 获取私网地址。节点通过它连接 6443，kubelet 使用私网 IP，Calico VXLAN 的 MTU 取 ovn0 的 MTU 减 50。
- 源地址为私网 IP 的回包查表 200，通过 OVN 网关返回。Pod 和 Service 网段继续查主路由表。可用 `ip rule`、`ip route show table 200` 验证。

## 清理

若已创建 FIP，先执行 `kubectl delete -f optional/06-fip.yaml`。仅在本例申请了 NAT EIP 时执行 `kubectl delete -f optional/05-eip.yaml`。复用的 EIP 请保留。

以下命令回收 VM、克隆盘、入群 Service、NAD 和私网，保留 `admin` 命名空间、公共模板以及 `default` 中共享的 DataSource、镜像 DV 和 PVC。

```bash
kubectl delete -f 03-master.yaml -f 04-worker.yaml --cascade=foreground --wait=true --timeout=180s
kubectl delete -f 02-network.yaml --timeout=120s
```

**仅在本例新建且没有其他使用方时**，继续回收 VPC 和路由器地址。复用 VPC 时跳过这两行，公共外网由管理员维护。

```bash
kubectl delete -f 01-vpc.yaml --timeout=120s
kubectl delete -f 00-router-eip.yaml --ignore-not-found
```
