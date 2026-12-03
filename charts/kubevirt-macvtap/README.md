# KubeVirt Macvtap Helm repository

Installs KubeVirt v1.10.0 with its Macvtap network binding declared directly in the `KubeVirt` custom resource. The chart also includes Multus CNI v4.3.2, Macvtap CNI, Device Plugin, Network Resources Injector, and a NetworkAttachmentDefinition.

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

The chart contains the complete upstream KubeVirt v1.10.0 operator manifest and Multus v4.3.2 deployment resources, so installation does not download YAML from GitHub or another remote manifest source. It also creates the `KubeVirt` CR. The CR itself contains:

The KubeVirt and NetworkAttachmentDefinition CRDs are stored under `crds/`, so Helm installs them before the `KubeVirt` and `NetworkAttachmentDefinition` resources.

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
| Macvtap binding in KubeVirt CR | `kubevirt.binding.enabled` | `true` |
| Macvtap CNI binary installation | `macvtap.cni.enabled` | `true` |
| Macvtap Device Plugin | `macvtap.devicePlugin.enabled` | `true` |
| Network Resources Injector | `networkResourcesInjector.enabled` | `true` |
| NetworkAttachmentDefinition | `nad.enabled` | `true` |

CNI and Device Plugin can be toggled independently. If `nad.enabled=true`, enable Multus, CNI, and Device Plugin. The Network Resources Injector is required for resource injection from the NAD in this setup; do not disable it when using this resource-backed Macvtap network.

The Helm release namespace, Multus namespace, and KubeVirt namespace are independent:

| Component | Values field | Default |
|---|---|---:|
| Helm release resources | `.Release.Namespace` / `namespaceOverride` | release namespace |
| Multus | `multus.namespace` | `kube-system` |
| Network Resources Injector | `networkResourcesInjector.namespace` | `kube-system` |
| KubeVirt operator and CR | `kubevirt.namespace` | `kubevirt` |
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
- If `cleanup.deleteVirtualMachines=true`, VM and VMI API objects in all namespaces are deleted before the KubeVirt custom resource. PVCs and backing storage are intentionally preserved. The default is `false` to protect VM definitions and data. With the default, uninstall is stopped if any VMI object still exists; shut down the VMs first or explicitly enable deletion.
- The Multus DaemonSet cleanup sidecar removes the chart-managed generated `/etc/cni/net.d/00-multus.conf`, Multus binaries, and Multus-specific host configuration when its Pod receives termination. The original primary CNI configuration is not removed.
- The Macvtap DaemonSet cleanup sidecar removes the chart-installed `/opt/cni/bin/macvtap` binary on Pod termination. Kubelet deregisters the Device Plugin when its process exits.
- Helm removes the chart-managed Deployments, DaemonSets, RBAC, Services, ConfigMaps, NAD, Namespace and PriorityClass resources.

For a disposable test environment where VM definitions should also be removed, set:

```yaml
cleanup:
  enabled: true
  deleteVirtualMachines: true
```

The KubeVirt and NetworkAttachmentDefinition CRDs under `crds/` are intentionally retained by Helm on uninstall. This avoids deleting cluster-wide API definitions and user data, and allows the same chart to be installed again without manually recreating CRDs. They can be removed only as a separate, explicitly destructive cluster-administration operation after confirming that no custom resources from any release depend on them.

After a successful uninstall, reinstall with the same command and values file; no manual webhook, APIService, CNI binary, or generated Multus config cleanup should be necessary. Node-local cleanup runs when the DaemonSet Pods terminate, so use `--wait` and ensure the nodes are reachable. If a node is powered off or unreachable during uninstall, its local files cannot be cleaned until that node returns and the cleanup Pod can terminate.

If you are reusing an existing Multus or KubeVirt installation, disable the corresponding chart component (`multus.enabled=false` or `kubevirt.enabled=false`). When enabled, this chart assumes ownership of the named Multus host files and KubeVirt installation. If `kubevirt.namespace` is shared with other applications, set `kubevirt.createNamespace=false` so Helm does not delete that namespace during uninstall.


## Uninstall and reinstall behavior (0.6.6)

Uninstall logic is isolated in `templates/uninstall-cleanup.yaml` and `templates/uninstall-host-cleanup.yaml`. The upstream/native component templates (KubeVirt Operator, Multus, Macvtap DaemonSet, and Network Resources Injector) are kept separate and are not modified to add cleanup sidecars or alter their security contexts.

The pre-delete Job removes chart-installed KubeVirt/injector API registrations and waits for the KubeVirt CR finalizer. A second pre-delete DaemonSet runs on Linux nodes and removes only the chart-managed Macvtap CNI binary and Multus auto-generated CNI config/binaries. It does not delete the primary CNI configuration, `/var/lib/cni`, network namespaces, CRDs, PVCs, or VM disks.

The host cleanup hook assumes this release owns the Multus installation and the `00-multus.conf` auto-generated config. Do not enable `multus.enabled` when Multus is managed by another release. All Linux nodes should be reachable and schedulable during uninstall so the host cleanup DaemonSet can run on each node.

### Uninstall cleanup image

The pre-delete cleanup Job requires an image that provides both `/bin/sh` and `kubectl`. The default is `alpine/kubectl:1.33.4`; keep this kubectl version within one minor version of the Kubernetes API server. Override `cleanup.image.repository` and `cleanup.image.tag` together when using another cluster version or a private registry. The official `registry.k8s.io/kubectl` image is distroless and does not provide `/bin/sh`, so it is not a drop-in replacement for this shell-based cleanup Job.
