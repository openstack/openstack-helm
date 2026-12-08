{{/*
Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

   http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/}}

{{/*
abstract: |
  Renders the OVSDB connection string that lists every member of the OVN
  northbound or southbound database, one per pod of its StatefulSet, as
  given by pod.replicas. The transport is ssl when OVN_SSL_ENABLE is "yes" in
  pod.envs.common or in the envs of the given component, as in ovnkube.sh,
  and tcp otherwise.
usage: |
  {{ tuple "sb" "northd" . | include "ovn.db_members" }}
return: |
  tcp:ovn-ovsdb-sb-0.ovn-ovsdb-sb.openstack.svc.cluster.local:6642,tcp:ovn-ovsdb-sb-1.ovn-ovsdb-sb.openstack.svc.cluster.local:6642,tcp:ovn-ovsdb-sb-2.ovn-ovsdb-sb.openstack.svc.cluster.local:6642
params: |
  0: the database, "nb" or "sb"
  1: the pod.envs key of the component the string is for
  2: the root context
*/}}
{{- define "ovn.db_members" -}}
{{- $db := index . 0 -}}
{{- $component := index . 1 -}}
{{- $envAll := index . 2 -}}
{{- $name := printf "ovn-ovsdb-%s" $db -}}
{{- $transport := "tcp" -}}
{{- range concat ($envAll.Values.pod.envs.common | default list) (index $envAll.Values.pod.envs $component | default list) -}}
{{-   if eq .name "OVN_SSL_ENABLE" -}}
{{-     $transport = ternary "ssl" "tcp" (eq (toString .value) "yes") -}}
{{-   end -}}
{{- end -}}
{{- $fqdn := tuple $name "internal" $envAll | include "helm-toolkit.endpoints.hostname_fqdn_endpoint_lookup" -}}
{{- $port := tuple $name "internal" "ovsdb" $envAll | include "helm-toolkit.endpoints.endpoint_port_lookup" -}}
{{- $members := list -}}
{{- range $i := until (index $envAll.Values.pod.replicas (printf "ovn_ovsdb_%s" $db) | int) -}}
{{-   $members = printf "%s:%s-%d.%s:%s" $transport $name $i $fqdn $port | append $members -}}
{{- end -}}
{{- include "helm-toolkit.utils.joinListWithComma" $members -}}
{{- end -}}
