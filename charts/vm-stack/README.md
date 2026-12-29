# vm-stack

## 安装

默认向已有的 `admin` 命名空间发布 VM 初始化文件。首次安装前由平台创建该命名空间，或设置 `--set vmCluster.bootstrap.enabled=false` 关闭。卸载保留命名空间。

```bash
# 普通安装
helm install vm-stack . -n kube-system --wait --timeout 20m

# 仅限独占测试环境，卸载时一并删除匹配的测试 VM、克隆盘和网络
helm install vm-stack . -n kube-system -f site.local.yaml --wait --timeout 20m \
  --set-string cleanup.labNamespace=vm-fip-test
```

## 卸载

默认先列出阻塞卸载的业务资源并停止。仅在独占测试环境，需要移除所有命名空间的虚拟机及其网络时，在卸载前升级发布以启用清理。Helm 使用发布中保存的 Hook，直接修改本地文件不会生效。

```bash
# 可选，清理所有命名空间的 VM、VMI、DataVolume、NAD 和配套网络，保留 PVC
helm upgrade vm-stack . -n kube-system --reuse-values --set cleanup.removeWorkloads=true --set-string cleanup.labNamespace="" --wait --timeout 20m
```

```bash
helm uninstall vm-stack -n kube-system --wait --timeout 20m
```

## 主要参数

直接修改根目录 [values.yaml](values.yaml)，或将集群差异写入 `site.local.yaml`，安装和升级时追加 `-f site.local.yaml`。

| 参数 | 配置说明 |
| --- | --- |
| `<组件>.enabled` | 四个组件默认启用。集群已有的组件在首次安装前关闭。 |
| `cdi.clone.globalEnabled` | 默认开启。通过 CDI 的 `cdi.kubevirt.io:clone-sourcer` 授予所有 ServiceAccount 跨命名空间克隆任意 PVC 的权限，包括业务盘。需租户隔离时设为 `false`。复用外部 CDI 时也可独立启用，须已有该角色。 |
| `vmCluster.bootstrap` | `enabled` 控制共享初始化文件。`namespace` 和 `name` 默认是 `admin` 和 `vm-cluster-bootstrap`，须与 VM 一致。节点参数由 cloud-init 写入。见 [双节点示例](validation/vm-cluster/README.md)。 |
| `global.registry.address` | 默认使用官方镜像。统一私有仓库时取消注释，填 `harbor.example.com/vm`。镜像直接放在该项目下，保留原名和标签。 |
| `kubevirt.images`、`cdi.images`、`multus.image`、`kube-ovn.global` | 分仓库部署时不设统一地址，分别修改镜像。完整清单见 [images.yaml](images.yaml)，也可作为 `-f` 参数。 |
| KubeVirt 和 CDI 的 `createNamespace`、`operator`、`spec` | 复用已有命名空间时设 `createNamespace: false`。`operator` 设置管理组件的副本数、资源和调度，`spec` 配置虚拟化及存储功能。 |
| `multus.resources`、`multus.initResources` | 分别配置守护进程和插件安装容器的 CPU、内存。 |
| `kube-ovn.ipv4`、`MASTER_NODES_LABEL` | `SVC_CIDR` 必须与集群 Service 网段一致。`POD_CIDR`、`JOIN_CIDR` 避开现有网段，控制节点标签按集群填写。 |
| `kube-ovn.cni_conf`、`networking`、`func` | 默认保留主 CNI，Kube-OVN 提供附加网络。可调整插件目录、隧道网卡及虚拟机 IP 保留策略。 |
| `cleanup.removeWorkloads` | 默认 `false`。开启会停止并删除全局 VM、VMI、DV 和 NAD，删除 OVN 浮动 IP、EIP、子网、VPC、VLAN、ProviderNetwork。保留系统盘 PVC、黄金镜像和命名空间。再次创建同名 VM 前先确认是否复用原盘。未完成的导入盘保留源信息，重装 CDI 后可能自动重试。其他不支持的依赖（如 VM 池、DataSource）仍会阻止清理。仅在四组件由本发布管理且 `deleteCRDs=true` 时可用，与 `labNamespace` 互斥。 |
| `cleanup.labNamespace` | 默认留空，遇到业务资源时停止卸载。仅在独占测试集群指定测试命名空间。卸载会删除该命名空间中标签 `lab=<命名空间>` 的 VM、随 VM 回收的克隆盘、附加网络和同标签的集群级 FIP、EIP、子网、VPC、VLAN、ProviderNetwork。保留命名空间、源镜像和存储端归档。 |
| `cleanup` | 配置卸载镜像、超时、CRD 和元数据回收。单个卸载 Job 在修改资源前检查依赖。 |

若预检查失败且发布停在 `uninstalling`，先查看 `kubectl -n kube-system logs -l app.kubernetes.io/component=pre-delete -c cleanup --tail=-1`。确认失败发生在清理前，可用 `helm history vm-stack -n kube-system` 找到原配置的修订号并执行 `helm rollback vm-stack <修订号> -n kube-system --wait`，然后再升级或清理。

默认启用 `cleanup.deleteCRDs`。卸载时先删除节点 IP、默认子网和 VPC，等控制器回收 OVN 逻辑交换机与路由器，再停止控制器。检查失败时保留现场，不强制移除 finalizer 或删除数据库。自定义 `cleanup.image` 需提供 Shell、cp 和可独立运行的 kubectl。启用 OVN TLS 时卸载 Job 所在命名空间需要 `kube-ovn-tls`。

## 升级组件

### KubeVirt

1. 从 [KubeVirt Releases](https://github.com/kubevirt/kubevirt/releases) 下载同版本的 `kubevirt-operator.yaml` 和 `kubevirt-cr.yaml`。
2. 在 `charts/kubevirt/` 下，将 CRD 写入 `crds/kubevirt.yaml`，命名空间变更合入 `templates/namespace.yaml`，其余资源写入 `files/operator.yaml`，Deployment 放最后。
3. 合并 `files/cr.yaml` 的差异，核对 `templates/operator.yaml` 的镜像环境变量。`virt-template` 镜像有独立版本。

### CDI

1. 从 [CDI Releases](https://github.com/kubevirt/containerized-data-importer/releases) 下载 `cdi-operator.yaml` 和 `cdi-cr.yaml`。
2. 在 `charts/cdi/` 下按上述方式更新 `crds/cdi.yaml`、命名空间模板和 `files/operator.yaml`，合并 `files/cr.yaml`。
3. 检查导入、克隆、上传镜像与 `templates/operator.yaml` 的映射，保留所需的存储特性开关。

### Multus

1. 从 [Multus 对应版本](https://github.com/k8snetworkplumbingwg/multus-cni/releases) 取 `deployments/multus-daemonset-thick.yml`。
2. 将 NAD CRD 放入 `charts/multus/crds/multus.yaml`，其余资源放入 `files/daemonset.yaml`，DaemonSet 放最后。核对两个容器名称、挂载路径和 `-thick` 镜像标签。

### Kube-OVN

1. 用 `helm pull kube-ovn --repo https://kubeovn.github.io/kube-ovn/ --version <目标版本> --untar --untardir dist/upstream` 获取新版。
2. 对比新版 CRD、默认网络和 finalizer，同步父包的 `templates/uninstall-cleanup.yaml`、`templates/_cleanup.tpl` 和 `templates/_lab.tpl`。将子包的 `templates/post-delete-hook.yaml` 移出子包，避免重复清理。
3. 用处理后的 `dist/upstream/kube-ovn/` 整体替换 `charts/kube-ovn/`，核对 `charts/kube-ovn/Chart.yaml` 的名称和版本。只保留展开的目录，避免同时提交同一依赖的 `.tgz`。发布时 `cr package` 会按依赖名查找本地目录。

### VM 初始化文件

更新 `files/vm-cluster/` 的 Python、Shell 和 systemd 文件，保留旧版 `cluster.env` 参数兼容性。升级后新建节点使用新脚本，已初始化节点继续使用系统盘中的副本。旧版发布升级时使用 `-f` 传入环境参数，避免 `--reuse-values` 忽略新增的默认值。

### 应用升级

- 更新本地子包 `Chart.yaml` 的 `version`、`appVersion` 和来源，同步父 `Chart.yaml` 的依赖版本并递增父包版本，提交更新后的 `Chart.lock`。同步根目录和子包的 `values.yaml` 及 `images.yaml`。
- 保留引导 CRD 的 `vm-stack.io/bootstrap` 注解。Helm 升级不会更新 `crds/` 中的已有 CRD，有变化时先按上游要求迁移并更新本包管理的 CRD。

```bash
helm dependency update . --skip-refresh
helm lint . --strict --with-subcharts
helm upgrade vm-stack . -n kube-system --reset-then-reuse-values --wait --timeout 20m
```
