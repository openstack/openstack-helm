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

{{- define "manila.share.instances" -}}
{{- $enabled := default "" .Values.conf.manila.DEFAULT.enabled_share_backends }}
{{- if not .Values.pod.split_share_backends }}
{{- $share := dict "name" "manila-share" "backend" "" "config" "" "cephfs" (contains "cephfs" $enabled) }}
{{- toYaml (dict $share.name $share) }}
{{- else }}
{{- $instances := dict }}
{{- range splitList "," $enabled }}
{{- $backend := trim . }}
{{- if $backend }}
{{- if eq $backend "DEFAULT" }}
{{- fail "DEFAULT cannot be used as a share backend section." }}
{{- end }}
{{- $name := printf "manila-share-%s" ($backend | lower | replace "_" "-") }}
{{- if hasKey $instances $name }}
{{- fail (printf "Share backends %s and %s produce the same StatefulSet name %s." (get $instances $name).backend $backend $name) }}
{{- end }}
{{- $section := get $.Values.conf.manila $backend | default dict }}
{{- $cephfs := contains "cephfs" $backend }}
{{- if $section.share_driver }}
{{- $cephfs = eq $section.share_driver "manila.share.drivers.cephfs.driver.CephFSDriver" }}
{{- end }}
{{- $config := dict "DEFAULT" (dict "enabled_share_backends" $backend) $backend $section | include "helm-toolkit.utils.to_oslo_conf" }}
{{- $_ := set $instances $name (dict
  "name" $name
  "secretName" (printf "%s-etc" $name)
  "backend" $backend
  "config" $config
  "cephfs" $cephfs
) }}
{{- end }}
{{- end }}
{{- if not $instances }}
{{- fail "pod.split_share_backends requires at least one backend in conf.manila.DEFAULT.enabled_share_backends." }}
{{- end }}
{{- toYaml $instances }}
{{- end }}
{{- end }}

{{- define "manila.share.labels" -}}
{{- $envAll := index . 0 }}
{{- $instance := index . 1 }}
{{- tuple $envAll "manila" "share" | include "helm-toolkit.snippets.kubernetes_metadata_labels" }}
{{- if $instance.backend }}
manila-share-backend: {{ $instance.name }}
{{- end }}
{{- end }}
