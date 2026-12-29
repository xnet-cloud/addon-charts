# KubeVirt Macvtap Helm repository

Installs KubeVirt v1.10.0 with its Macvtap network binding declared directly in the `KubeVirt` custom resource, plus CDI v1.67.0 for data volume and VM disk import. The chart also includes Multus CNI v4.3.2, Macvtap CNI, Device Plugin, Network Resources Injector, and a NetworkAttachmentDefinition.

> Compatibility: KubeVirt v1.10.0 is built for Kubernetes v1.37 and supports v1.35-v1.37. Kubernetes v1.33.4 is outside the supported range.

## Local validation and installation

```bash
cd kubevirt-macvtap
helm lint .
helm template kubevirt-macvtap . -n kube-system
helm install kubevirt-macvtap . -n kube-system --create-namespace \
  --set kubevirt.namespace=kubevirt \
  --set macvtap.devicePlugin.lowerDevice=eno1 \
  --set nad.namespace=default \
  --wait --timeout 40m
```

The chart contains the complete upstream KubeVirt v1.10.0 and CDI v1.67.0 operator manifests plus Multus v4.3.2 deployment resources, so installation does not download YAML from GitHub or another remote manifest source. It also creates the `KubeVirt` CR and the cluster-scoped `CDI` resource. The KubeVirt CR itself contains:

The KubeVirt, CDI, and NetworkAttachmentDefinition CRDs are stored under `crds/`, so Helm installs them before the `KubeVirt`, `CDI`, and `NetworkAttachmentDefinition` resources.

```yaml
spec:
  configuration:
    network:
      binding:
        macvtap:
          domainAttachmentType: tap
```

There is no `kubectl patch` or separate binding-registration command. The chart does not install a separate KubeVirt readiness Job; check `KubeVirt/kubevirt` manually after installation.

## Component switches

| Component | Values switch | Default |
|---|---|---:|
| Multus CNI | `multus.enabled` | `true` |
| KubeVirt operator and CR | `kubevirt.enabled` | `true` |
| CDI operator and cluster-scoped CDI resource | `cdi.enabled` | `true` |
| Macvtap binding in KubeVirt CR | `kubevirt.binding.enabled` | `true` |
| Macvtap CNI binary installation | `macvtap.cni.enabled` | `true` |
| Macvtap Device Plugin | `macvtap.devicePlugin.enabled` | `true` |
| Network Resources Injector | `networkResourcesInjector.enabled` | `true` |
| NetworkAttachmentDefinition | `nad.enabled` | `true` |

The CRDs under `crds/` are installed before the chart resources. As with KubeVirt, disabling `cdi.enabled` prevents the CDI Operator and CDI resource from being managed but does not remove the CDI CRD. CNI and Device Plugin can be toggled independently. If `nad.enabled=true`, enable Multus, CNI, and Device Plugin. The Network Resources Injector is required for resource injection from the NAD in this setup; do not disable it when using this resource-backed Macvtap network.

The Helm release namespace, Multus namespace, and KubeVirt namespace are independent:

| Component | Values field | Default |
|---|---|---:|
| Helm release resources | `.Release.Namespace` / `namespaceOverride` | release namespace |
| Multus | `multus.namespace` | `kube-system` |
| Network Resources Injector | `networkResourcesInjector.namespace` | `kube-system` |
| KubeVirt operator and CR | `kubevirt.namespace` | `kubevirt` |
| CDI operator and control-plane workloads | `cdi.namespace` | `cdi` |
| CDI custom resource | cluster-scoped | name `cdi` |
| KubeVirt namespace ownership | `kubevirt.createNamespace` | `true` |

## Prerequisites

- Kubernetes v1.35-v1.37 for supported KubeVirt v1.10 operation.
- A working default CNI is installed. Multus thick mode derives its primary network from the first CNI configuration on each node.
- The physical NIC exists on every node where a VM using this network may run.
- KVM available on nodes, or set `kubevirt.useEmulation=true`.
- Cluster nodes can pull the configured container images. No outbound access to GitHub is required for chart installation.
- `nad.namespace` must already exist.

## Reuse an existing KubeVirt installation

```bash
helm install kubevirt-macvtap . -n kube-system --create-namespace \
  --set kubevirt.enabled=true \
  --set macvtap.devicePlugin.lowerDevice=eno1 \
  --set nad.namespace=default
```

When `kubevirt.enabled=false`, the chart does not modify an existing KubeVirt CR. The existing installation must already have the `macvtap` binding registered.

To reuse an existing Multus installation, set `multus.enabled=false`. The existing installation must provide the `NetworkAttachmentDefinition` CRD and a running Multus DaemonSet.

## Configuration example

```yaml
multus:
  enabled: true
  namespace: kube-system
  image:
    repository: ghcr.io/k8snetworkplumbingwg/multus-cni
    tag: snapshot-thick
kubevirt:
  enabled: true
  namespace: kubevirt
  binding:
    enabled: true
    name: macvtap
    domainAttachmentType: tap
  useEmulation: false
cdi:
  enabled: true
  namespace: cdi
  createNamespace: true
  images:
    registry: quay.io/kubevirt
    tag: v1.67.0
    pullPolicy: IfNotPresent
macvtap:
  cni:
    enabled: true
    cniBinDir: /opt/cni/bin
  devicePlugin:
    enabled: true
    resourceName: dataplane
    lowerDevice: eno1
    mode: bridge
    capacity: 10
networkResourcesInjector:
  enabled: true
  namespace: kube-system
  insecure: true
nad:
  enabled: true
  name: macvtap-vm-test
  namespace: default
  mtu: 1500
```

## CDI images

CDI uses the native image names `cdi-operator`, `cdi-apiserver`, `cdi-controller`, `cdi-importer`, `cdi-cloner`, `cdi-uploadproxy`, and `cdi-uploadserver`. The default configuration uses official images from `quay.io/kubevirt`.

To use a private mirror that preserves those image names, override the registry prefix:

```yaml
cdi:
  images:
    registry: xnet.registry.io:8443/xnet-cloud/kubevirt
    tag: v1.67.0
    pullPolicy: IfNotPresent
  imagePullSecrets:
    - name: registry-credentials
```

`imagePullSecrets` is applied both to `cdi-operator` and to the CDI-managed workload pods. Ensure each referenced Secret exists in the CDI namespace.

## VM network reference

```yaml
interfaces:
  - name: lan
    binding:
      name: macvtap
networks:
  - name: lan
    multus:
      networkName: macvtap-vm-test
```

Macvtap does not provide IPAM. Configure DHCP or guest static addressing separately.

## Uninstall and reinstall

The chart includes an uninstall lifecycle for resources that Helm alone cannot safely remove. Use `helm uninstall` with `--wait` so the pre-delete Job and node cleanup sidecars have time to finish:

```bash
helm uninstall kubevirt-macvtap -n kube-system --wait --timeout 45m
```

Uninstall behavior:

- A Helm `pre-delete` Job removes the Network Resources Injector's dynamically-created MutatingWebhookConfiguration, Service and TLS Secret (the upstream installer creates these outside the Helm manifest), then removes KubeVirt admission webhook registrations, deletes the configured `KubeVirt` custom resource while `virt-operator` is still running, waits for its finalizer/managed components to be removed, and then deletes the KubeVirt APIService and known v1.10 webhook leftovers.
- When CDI is enabled, the same pre-delete Job deletes the cluster-scoped `CDI` resource while `cdi-operator` is still running and waits for its finalizer before Helm removes the CDI Operator.
- If `cleanup.deleteVirtualMachines=true`, VM and VMI API objects in all namespaces are deleted before the KubeVirt custom resource. PVCs and backing storage are intentionally preserved. The current chart default is `true`; set it to `false` when VM definitions must be preserved. When false, cleanup logs a warning if VMI objects remain and continues without deleting them.
- The Multus DaemonSet cleanup sidecar removes the chart-managed generated `/etc/cni/net.d/00-multus.conf`, Multus binaries, and Multus-specific host configuration when its Pod receives termination. The original primary CNI configuration is not removed.
- The Macvtap DaemonSet cleanup sidecar removes the chart-installed `/opt/cni/bin/macvtap` binary on Pod termination. Kubelet deregisters the Device Plugin when its process exits.
- Helm removes the chart-managed Deployments, DaemonSets, RBAC, Services, ConfigMaps, NAD, Namespace and PriorityClass resources.

For a disposable test environment where VM definitions should also be removed, set:

```yaml
cleanup:
  enabled: true
  deleteVirtualMachines: true
```

The cleanup Job treats missing CRD APIs as normal during partial or repeated uninstall operations. It checks Kubernetes API discovery before deleting custom resources, retries transient failures according to `cleanup.retryCount` with `cleanup.retryDelaySeconds` between attempts, logs warnings instead of failing the Job, and always reaches its final completion message. Review the Job logs for `WARNING:` entries because the Job can complete successfully while leaving a resource for manual investigation.

The KubeVirt, CDI, and NetworkAttachmentDefinition CRDs under `crds/` are intentionally retained by Helm on uninstall. This avoids deleting cluster-wide API definitions and user data, and allows the same chart to be installed again without manually recreating CRDs. They can be removed only as a separate, explicitly destructive cluster-administration operation after confirming that no custom resources from any release depend on them.

After a successful uninstall, reinstall with the same command and values file; no manual webhook, APIService, CNI binary, or generated Multus config cleanup should be necessary. Node-local cleanup runs when the DaemonSet Pods terminate, so use `--wait` and ensure the nodes are reachable. If a node is powered off or unreachable during uninstall, its local files cannot be cleaned until that node returns and the cleanup Pod can terminate.

If you are reusing an existing Multus or KubeVirt installation, disable the corresponding chart component (`multus.enabled=false` or `kubevirt.enabled=false`). When enabled, this chart assumes ownership of the named Multus host files and KubeVirt installation. If `kubevirt.namespace` is shared with other applications, set `kubevirt.createNamespace=false` so Helm does not delete that namespace during uninstall.


## Uninstall and reinstall behavior (0.6.6)

Uninstall logic is isolated in `templates/uninstall-cleanup.yaml` and `templates/uninstall-host-cleanup.yaml`. The upstream/native component templates (KubeVirt Operator, Multus, Macvtap DaemonSet, and Network Resources Injector) are kept separate and are not modified to add cleanup sidecars or alter their security contexts.

The pre-delete Job removes chart-installed KubeVirt/injector API registrations and waits for the KubeVirt CR finalizer. A second pre-delete DaemonSet runs on Linux nodes and removes only the chart-managed Macvtap CNI binary and Multus auto-generated CNI config/binaries. It does not delete the primary CNI configuration, `/var/lib/cni`, network namespaces, CRDs, PVCs, or VM disks.

The host cleanup hook assumes this release owns the Multus installation and the `00-multus.conf` auto-generated config. Do not enable `multus.enabled` when Multus is managed by another release. All Linux nodes should be reachable and schedulable during uninstall so the host cleanup DaemonSet can run on each node.

### Uninstall cleanup image

The pre-delete cleanup Job requires an image that provides both `/bin/sh` and `kubectl`. The default is `alpine/kubectl:1.33.4`; keep this kubectl version within one minor version of the Kubernetes API server. Override `cleanup.image.repository` and `cleanup.image.tag` together when using another cluster version or a private registry. The official `registry.k8s.io/kubectl` image is distroless and does not provide `/bin/sh`, so it is not a drop-in replacement for this shell-based cleanup Job.
