
# XNET Cloud Helm Charts

Helm charts for XNET Cloud platform.

## Requirements

- Kubernetes
- Helm 3.x

## Add Helm Repository

```bash
helm repo add xnet-cloud \
  https://github.com/xnet-cloud/addon-charts

helm repo update
```

## Search Charts

```bash
helm search repo xnet-cloud
```

## Install KubeVirt Macvtap

```bash
helm install kubevirt-macvtap \
  xnet-cloud/kubevirt-macvtap \
  -n kubevirt \
  --create-namespace
```

## Install XNET Cloud

```bash
helm install xnet-cloud \
  xnet-cloud/xnet-cloud \
  -n xnet-cloud \
  --create-namespace
```

## Update Repository

```bash
helm repo update
```

## Uninstall

```bash
helm uninstall kubevirt-macvtap -n kubevirt
```
