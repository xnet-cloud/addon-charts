# XNET Cloud Helm Charts

Helm charts for XNET Cloud platform.

## Requirements

- Kubernetes
- Helm 3.x

## Add Helm Repository

```bash
helm repo add xnet-cloud \
  https://xnet-cloud.github.io/addon-charts
```

## Update Repository

```bash
helm repo update
```

## Search Charts

```bash
helm search repo xnet-cloud
```

## Install XNET-Cloud

```bash
helm install xnet-cloud \
  xnet-cloud/xnet-cloud \
  -n xnet \
  --create-namespace
```
## Uninstall XNET-Cloud

```bash
helm uninstall xnet-cloud -n xnet
```

## Install KubeVirt Macvtap

```bash
helm install kubevirt-macvtap \
  xnet-cloud/kubevirt-macvtap \
  -n kube-system \
  --create-namespace \
  --set macvtap.devicePlugin.lowerDevice=eno1
```
## Uninstall KubeVirt Macvtap

```bash
helm uninstall kubevirt-macvtap -n kube-system
```