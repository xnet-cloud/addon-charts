{{- define "vmstack.lab" -}}
lab={{ .Values.cleanup.labNamespace | default "" | quote }}
planning=yes
vms="" instances="" disks="" importers="" vmips=""
fips="" eips="" ports="" nads="" private="" vpcs="" external="" vlans="" providers=""
# Keep a namespace and UID for every candidate. Nothing is removed during discovery.
plan_item() {
  ns=${item%/*}
  name=${item#*/}
  ref="$api/$name"
  entry="${ns:-default}:$ref:$uid"
  case "$api" in
    virtualmachines.kubevirt.io)
      {{- if .Values.cleanup.labNamespace }}
      [ "$ns" = "$lab" ] && [ "$tag" = "$lab" ] || return 1
      {{- end }}
      vms="$vms $entry" ;;
    virtualmachineinstances.kubevirt.io|datavolumes.cdi.kubevirt.io)
      {{- if .Values.cleanup.labNamespace }}
      [ "$ns" = "$lab" ] || return 1
      parent=$(kubectl -n "$ns" get "$ref" -o jsonpath='{.metadata.ownerReferences[?(@.kind=="VirtualMachine")].uid}') || exit 1
      case " $vms " in *":$parent "*) return 0 ;; *) return 1 ;; esac
      {{- else }}
      case "$api" in
        virtualmachineinstances.*) instances="$instances $entry" ;;
        datavolumes.*) disks="$disks $entry" ;;
      esac
      {{- end }} ;;
    ips.kubeovn.io)
      vm=$(kubectl get "$ref" -o jsonpath='{.spec.namespace}:virtualmachines.kubevirt.io/{.spec.podName}') || exit 1
      case " $vms " in *" $vm:"*) vmips="$vmips $ref" ;; *) return 1 ;; esac ;;
    network-attachment-definitions.*|ovn-fips.*|ovn-eips.*|subnets.*|vpcs.*|vlans.*|provider-networks.*)
      {{- if .Values.cleanup.labNamespace }}
      [ "$tag" = "$lab" ] && { [ -z "$ns" ] || [ "$ns" = "$lab" ]; } || return 1
      {{- end }}
      case "$api" in
        network-attachment-definitions.*) nads="$nads $entry" ;;
        ovn-fips.*) fips="$fips $entry" ;;
        ovn-eips.*)
          role=$(kubectl get "$ref" -o jsonpath='{.spec.type}') || exit 1
          case "$role" in nat) eips="$eips $entry" ;; lrp) ports="$ports $entry" ;; *) return 1 ;; esac ;;
        subnets.*)
          vlan=$(kubectl get "$ref" -o jsonpath='{.spec.vlan}') || exit 1
          if [ -n "$vlan" ]; then external="$external $entry"; else private="$private $entry"; fi ;;
        vpcs.*) vpcs="$vpcs $entry" ;;
        vlans.*) vlans="$vlans $entry" ;;
        provider-networks.*) providers="$providers $entry" ;;
      esac ;;
    *) return 1 ;;
  esac
}
remove_entry() {
  ns=${1%%:*}
  ref=${1#*:}; ref=${ref%:*}
  current=$(kubectl -n "$ns" get "$ref" --ignore-not-found -o jsonpath='{.metadata.uid}:{.metadata.labels.lab}')
  [ -n "$current" ] || return 0
  [ "${current%:*}" = "${1##*:}" ] || stop "replaced $ns/$ref"
  {{- if .Values.cleanup.labNamespace }}
  [ "${current#*:}" = "$lab" ] || stop "changed lab label on $ns/$ref"
  {{- else }}
  case "$ref" in datavolumes.*)
    # A registry importer belongs to its PVC and can outlive the CDI controller.
    claim=$(kubectl -n "$ns" get "pvc/${ref#*/}" --ignore-not-found -o jsonpath='{.metadata.uid}:{.metadata.annotations.cdi\.kubevirt\.io/storage\.import\.importPodName}')
    case "$claim" in *:?*) importers="$importers $ns:$claim" ;; esac ;;
  esac
  {{- end }}
  shift
  case "$ref" in
    *.kubeovn.io/*) remove "$ref" "$@" ;;
    *) remove -n "$ns" "$ref" "$@" ;;
  esac
}
{{- if .Values.cleanup.removeWorkloads }}
remove_importers() {
  for record in $importers; do
    ns=${record%%:*}; pod=${record##*:}; claim=${record#*:}
    identity=$(kubectl -n "$ns" get pod "$pod" --ignore-not-found -o jsonpath='{.metadata.labels.cdi\.kubevirt\.io}:{.metadata.ownerReferences[?(@.kind=="PersistentVolumeClaim")].uid}')
    [ "$identity" = "importer:${claim%:*}" ] || continue
    # kubectl delete --wait uses list/watch. Poll only this verified pod.
    kubectl -n "$ns" delete pod "$pod" --ignore-not-found --wait=false
    remaining={{ .Values.cleanup.waitSeconds }}
    while :; do
      found=$(kubectl -n "$ns" get pod "$pod" --ignore-not-found -o name)
      [ -n "$found" ] || break
      [ "$remaining" -gt 0 ] || stop "importer $ns/$pod is still terminating"
      sleep 2
      remaining=$((remaining-2))
    done
  done
}
{{- end }}
remove_workloads() {
  planning=no
  for entry in $fips $eips; do remove_entry "$entry"; done
  {{- if .Values.cleanup.removeWorkloads }}
  # Orphan first so VM deletion cannot cascade to the DataVolumes and PVCs.
  for entry in $vms; do remove_entry "$entry" --cascade=orphan; done
  for entry in $instances; do remove_entry "$entry" --cascade=foreground; done
  for entry in $disks; do remove_entry "$entry" --cascade=orphan; done
  {{- else }}
  for entry in $vms; do remove_entry "$entry" --cascade=foreground; done
  {{- end }}
  for ref in $vmips; do
    exists=$(kubectl get "$ref" --ignore-not-found -o name)
    [ -z "$exists" ] || kubectl wait --for=delete "$ref" --timeout="$timeout"
  done
  for entry in $nads $private $vpcs $ports $external $vlans $providers; do remove_entry "$entry"; done
  check virtualmachines.kubevirt.io virtualmachineinstances.kubevirt.io datavolumes.cdi.kubevirt.io network-attachment-definitions.k8s.cni.cncf.io
  check ips.kubeovn.io subnets.kubeovn.io vpcs.kubeovn.io ovn-eips.kubeovn.io ovn-fips.kubeovn.io vlans.kubeovn.io provider-networks.kubeovn.io
}
{{- end }}
