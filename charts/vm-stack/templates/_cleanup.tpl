{{- define "vmstack.cleanup" -}}
{{- $ovn := index .Values "kube-ovn" | default dict -}}
# Use the projected service account token without putting it in the command line.
sa=/var/run/secrets/kubernetes.io/serviceaccount
host=$KUBERNETES_SERVICE_HOST
case "$host" in *:*) host="[$host]" ;; esac
export KUBECONFIG=/tmp/hook.yaml
cat > "$KUBECONFIG" <<EOF
apiVersion: v1
kind: Config
current-context: hook
contexts: [{name: hook, context: {cluster: local, user: hook}}]
clusters: [{name: local, cluster: {server: "https://$host:$KUBERNETES_SERVICE_PORT", certificate-authority: "$sa/ca.crt"}}]
users: [{name: hook, user: {tokenFile: "$sa/token"}}]
EOF

timeout={{ .Values.cleanup.waitSeconds }}s
release='{{ .Release.Namespace }}/{{ .Release.Name }}'
owner='{.metadata.annotations.meta\.helm\.sh/release-namespace}/{.metadata.annotations.meta\.helm\.sh/release-name}'
stop() { echo "Uninstall blocked: $*" >&2; exit 1; }
remove() { kubectl delete "$@" --ignore-not-found --wait --timeout="$timeout"; }

{{- if or .Values.cleanup.labNamespace .Values.cleanup.removeWorkloads }}
{{ include "vmstack.lab" . }}
{{- end }}
retired=no
scanning=yes
blocked=0
block() {
  [ "$scanning" = yes ] || stop "$*"
  echo "Blocker: $*" >&2
  blocked=$((blocked+1))
}
check() {
  for api in "$@"; do
    crd=$(kubectl get crd "$api" --ignore-not-found -o jsonpath="$owner")
    [ -n "$crd" ] || continue
    {{- if and $ovn.enabled .Values.cleanup.deleteCRDs }}
    case "$api" in *.kubeovn.io) [ "$crd" = "$release" ] || stop "$api belongs to $crd" ;; esac
    {{- end }}
    items=$(kubectl get "$api" -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}:{.metadata.uid}:{.metadata.labels.lab}{"\n"}{end}')
    if [ "$retired" = yes ] && [ -n "$items" ]; then stop "unexpected $api after cleanup: $items"; fi
    for record in $items; do
      item=${record%%:*}
      uid=${record#*:}; uid=${uid%:*}
      tag=${record##*:}
      case "$api:$item" in
        {{- if $ovn.enabled }}
        ips.kubeovn.io:/node-*)
          node=$(kubectl get "$api/${item#/}" -o jsonpath='{.spec.subnet}/{.spec.nodeName}')
          [ "$node" = "{{ $ovn.networking.NODE_SUBNET }}/${item#/node-}" ] || block "unexpected node IP $item" ;;
        subnets.kubeovn.io:/{{ $ovn.networking.DEFAULT_SUBNET | quote }}|subnets.kubeovn.io:/{{ $ovn.networking.NODE_SUBNET | quote }}) ;;
        vpcs.kubeovn.io:/{{ $ovn.networking.DEFAULT_VPC | quote }}) ;;
        {{- end }}
        *)
          {{- if or .Values.cleanup.labNamespace .Values.cleanup.removeWorkloads }}
          if [ "$planning" = yes ] && plan_item; then continue; fi
          {{- end }}
          block "$api $item still exists"; continue ;;
      esac
      {{- if and $ovn.enabled .Values.cleanup.deleteCRDs }}
      finalizers=$(kubectl get "$api/${item#/}" -o jsonpath='{.metadata.finalizers[*]}')
      case "$finalizers" in ""|kubeovn.io/kube-ovn-controller) ;; *) block "$api $item has other finalizers" ;; esac
      {{- end }}
    done
  done
}
{{- end }}

{{- define "vmstack.ovn" -}}
{{- $ovn := index .Values "kube-ovn" -}}
default_net={{ $ovn.networking.DEFAULT_SUBNET | quote }}
join_net={{ $ovn.networking.NODE_SUBNET | quote }}
router={{ $ovn.networking.DEFAULT_VPC | quote }}
{{- if eq $ovn.installMode "dataPlaneOnly" }}
db={{ include "kubeovn.externalOvnNbAddress" (index .Subcharts "kube-ovn") | quote }}
{{- else }}
# Read the service IP explicitly because the hook may run in another namespace.
svc=$(kubectl -n {{ $ovn.namespace | quote }} get svc ovn-nb -o jsonpath="$owner {.spec.clusterIP}")
[ "${svc% *}" = "$release" ] || stop "foreign ovn-nb service"
addr=${svc##* }
case "$addr" in *:*) addr="[$addr]" ;; esac
db="{{ ternary "ssl" "tcp" $ovn.networking.ENABLE_SSL }}:$addr:6641"
{{- end }}
nb_names() {
  ovn-nbctl --timeout=10 --db="$db" {{ if $ovn.networking.ENABLE_SSL }}-p /var/run/tls/key -c /var/run/tls/cert -C /var/run/tls/cacert {{ end }}--data=bare --no-heading --columns=name list "$1"
}
# Verify connectivity before making any changes.
nb_names Logical_Router >/dev/null
retire_ovn() {
  ips=$(kubectl get ips.kubeovn.io -o name)
  for ip in $ips; do
    case "$ip" in ip.kubeovn.io/node-*) remove "$ip" ;; *) stop "unexpected IP $ip" ;; esac
  done
  remove subnets.kubeovn.io "$default_net" "$join_net"
  remove vpcs.kubeovn.io "$router"

  # Controller delete handlers may run after the CRs disappear.
  remaining={{ .Values.cleanup.waitSeconds }}
  while :; do
    routers=$(nb_names Logical_Router)
    switches=$(nb_names Logical_Switch)
    pending=""
    for name in $routers; do [ "$name" != "$router" ] || pending="$pending $name"; done
    for name in $switches; do
      case "$name" in "$default_net"|"$join_net") pending="$pending $name" ;; esac
    done
    [ -n "$pending" ] || break
    [ "$remaining" -gt 0 ] || stop "OVN still contains:$pending"
    sleep 2
    remaining=$((remaining-2))
  done
  retired=yes
  check ips.kubeovn.io subnets.kubeovn.io vpcs.kubeovn.io
  echo "OVN cleanup verified: $router $default_net $join_net absent"
}
{{- end }}

{{- define "vmstack.owned" -}}
owned() {
  exists=$(kubectl get crd "$1" --ignore-not-found -o name)
  [ -n "$exists" ] || return 0
  found=$(kubectl get "$1" -A -o jsonpath="{range .items[*]}{.metadata.namespace}/{.metadata.name} $owner{end}")
  [ -z "$found" ] || [ "$found" = "$2 $release" ] || stop "unexpected $1: $found"
}
remove_instance() {
  exists=$(kubectl get crd "$1" --ignore-not-found -o name)
  [ -z "$exists" ] || remove "$@"
}
{{- end }}

{{- define "vmstack.removeCRD" -}}
remove_crd() {
  actual=$(kubectl get crd "$1" --ignore-not-found -o jsonpath="$owner")
  [ -n "$actual" ] || return 0
  if [ "$#" = 1 ]; then
    [ "$actual" = "$release" ] || stop "$1 belongs to $actual"
  else
    marker=$(kubectl get crd "$1" -o jsonpath='{.metadata.annotations.vm-stack\.io/bootstrap}')
    [ "$marker" = "$2" ] || return 0
    [ "$actual" = / ] || [ "$actual" = "$release" ] || return 0
  fi
  check "$1"
  remove crd "$1"
}
{{- end }}

{{- define "vmstack.metadata" -}}
{{- $kv := (.Values.kubevirt | default dict).enabled -}}
{{- $ovn := index .Values "kube-ovn" | default dict -}}
{{- $net := and $ovn.enabled (ne $ovn.installMode "controlPlaneOnly") -}}
nodes=$(kubectl get nodes -o name)
for node in $nodes; do
  {{- if $kv }}
  heartbeat=$(kubectl get "$node" -o jsonpath='{.metadata.annotations.kubevirt\.io/heartbeat}')
  if [ -n "$heartbeat" ]; then
    keys=$(kubectl get "$node" -o go-template='{{ `{{range $key, $value := .metadata.labels}}{{println $key}}{{end}}` }}')
    set --
    for key in $keys; do
      case "$key" in
        cpu-feature.node.kubevirt.io/*|cpu-model.node.kubevirt.io/*|cpu-model-migration.node.kubevirt.io/*|cpu-vendor.node.kubevirt.io/*|host-model-cpu.node.kubevirt.io/*|host-model-required-features.node.kubevirt.io/*|hyperv.node.kubevirt.io/*|machine-type.node.kubevirt.io/*|kubevirt.io/schedulable) set -- "$@" "$key-" ;;
      esac
    done
    if [ "$#" -gt 0 ]; then kubectl label "$node" "$@"; fi
    kubectl annotate "$node" kubevirt.io/heartbeat- kubevirt.io/ksm-handler-managed-
  fi
  {{- end }}
  {{- if $net }}
  port=$(kubectl get "$node" -o jsonpath='{.metadata.annotations.ovn\.kubernetes\.io/port_name}')
  if [ "$port" = "node-${node#*/}" ]; then
    kubectl annotate "$node" ovn.kubernetes.io/allocated- ovn.kubernetes.io/chassis- ovn.kubernetes.io/cidr- ovn.kubernetes.io/gateway- ovn.kubernetes.io/ip_address- ovn.kubernetes.io/logical_switch- ovn.kubernetes.io/mac_address- ovn.kubernetes.io/port_name-
  fi
  {{- end }}
done
{{- if $net }}
namespaces=$(kubectl get namespaces -o name)
for ns in $namespaces; do
  subnet=$(kubectl get "$ns" -o jsonpath='{.metadata.annotations.ovn\.kubernetes\.io/logical_switch}')
  if [ "$subnet" = {{ $ovn.networking.DEFAULT_SUBNET | quote }} ]; then
    kubectl annotate "$ns" ovn.kubernetes.io/logical_switch- ovn.kubernetes.io/cidr- ovn.kubernetes.io/exclude_ips-
  fi
done
kubectl -n {{ $ovn.namespace | quote }} delete lease kube-ovn-controller --ignore-not-found --wait=false
{{- end }}
{{- end }}
