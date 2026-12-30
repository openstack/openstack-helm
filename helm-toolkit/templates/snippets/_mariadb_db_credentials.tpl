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
  Returns the revision of the database credentials of a chart that declares
  its database with MariaDB custom resources, or nothing when
  manifests.mariadb_db or mariadb_db.credentials_marker is off. Whoever
  changes the credentials of a Connection raises the revision in the same
  values. See doc/source/specs/2027.1/credentials_rotation.rst.
values: |
  manifests:
    mariadb_db: true
  mariadb_db:
    credentials_marker: true
    credentials_revision: 3
usage: |
  {{ include "helm-toolkit.snippets.mariadb_db_credentials_revision" . }}
return: |
  3
*/}}

{{- define "helm-toolkit.snippets.mariadb_db_credentials_revision" -}}
{{- $envAll := . -}}
{{- if and $envAll.Values.manifests.mariadb_db $envAll.Values.mariadb_db.credentials_marker -}}
{{- $revision := $envAll.Values.mariadb_db.credentials_revision | default 0 -}}
{{- /* A number from a values file is a float, which would print as 1e+06. */}}
{{- if kindIs "float64" $revision -}}
{{- $revision = int64 $revision -}}
{{- end -}}
{{- $revision | toString -}}
{{- end -}}
{{- end -}}

{{/*
abstract: |
  Returns the comment line that marks the credentials of a connection
  snippet, or nothing when the marker is off. It goes at the top of the
  format of a Connection, so that the controller renders it into the snippet
  together with the connection.
values: |
  manifests:
    mariadb_db: true
  mariadb_db:
    credentials_marker: true
    credentials_revision: 3
usage: |
  format: |
  {{- with include "helm-toolkit.snippets.mariadb_db_credentials_line" $envAll }}
    {{ . }}
  {{- end }}
    [database]
return: |
  # credentials-marker: 3
*/}}

{{- define "helm-toolkit.snippets.mariadb_db_credentials_line" -}}
{{- with include "helm-toolkit.snippets.mariadb_db_credentials_revision" . -}}
# credentials-marker: {{ . }}
{{- end -}}
{{- end -}}

{{/*
abstract: |
  Makes the kubernetes-entrypoint init container of a workload wait until the
  connection snippets projected into the pod carry the marker line. Adds a
  file dependency per snippet to the dependencies of the component, and
  returns the mounts of the init container with the snippet volume added, as
  YAML, or nothing when the marker is off. The pod template changes with the
  line, so the workload rolls when the revision changes.
values: |
  manifests:
    mariadb_db: true
  mariadb_db:
    credentials_marker: true
    credentials_revision: 3
  dependencies:
    static:
      api: {}
usage: |
  {{- $mounts_init = dict "envAll" $envAll "component" "api" "mounts" $mounts_init "volume" "keystone-etc-snippets" "mountPath" "/etc/keystone/keystone.conf.d/" "files" (list "database.conf") | include "helm-toolkit.snippets.mariadb_db_credentials_wait" | fromYamlArray | default $mounts_init }}
return: |
  - mountPath: /etc/keystone/keystone.conf.d/
    name: keystone-etc-snippets
    readOnly: true
*/}}

{{- define "helm-toolkit.snippets.mariadb_db_credentials_wait" -}}
{{- $envAll := index . "envAll" -}}
{{- $line := include "helm-toolkit.snippets.mariadb_db_credentials_line" $envAll -}}
{{- if $line -}}
{{- $component := index . "component" -}}
{{- $mountPath := index . "mountPath" -}}
{{- $deps := dict -}}
{{- if eq $component "pod_dependency" -}}
{{- $deps = $envAll.Values.pod_dependency -}}
{{- else -}}
{{- if not (index $envAll.Values.dependencies.static $component) -}}
{{- $_ := set $envAll.Values.dependencies.static $component dict -}}
{{- end -}}
{{- $deps = index $envAll.Values.dependencies.static $component -}}
{{- end -}}
{{- $files := $deps.files | default list -}}
{{- range index . "files" -}}
{{- $file := dict "path" (printf "%s/%s" (trimSuffix "/" $mountPath) .) "line" $line -}}
{{- if not (has $file $files) -}}
{{- $files = append $files $file -}}
{{- end -}}
{{- end -}}
{{- $_ := set $deps "files" $files -}}
{{- $mount := dict "name" (index . "volume") "mountPath" $mountPath "readOnly" true -}}
{{- toYaml (append (index . "mounts" | default list) $mount) -}}
{{- end -}}
{{- end -}}
