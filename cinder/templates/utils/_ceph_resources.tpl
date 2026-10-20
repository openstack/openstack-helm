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

{{- /*
Whether the pool and user of the internal RBD volume backend are declared as
Ceph custom resources. That is the only backend the storage-init job creates
a pool and a user for. Returns "true" or "false".
*/ -}}
{{- define "cinder.utils.ceph_resources_volume" -}}
{{- $backend := index .Values.conf.backends .Values.ceph_client.internal_ceph_backend -}}
{{- printf "%v" (and .Values.manifests.ceph_resources (eq "true" (dict "backend" $backend | include "cinder.utils.is_ceph_backend"))) -}}
{{- end -}}

{{- /*
Whether the pool and user of the Ceph backup driver are declared as Ceph
custom resources. A backup cluster outside this deployment is not, because the
resources can only describe the cluster they are reconciled against. Returns
"true" or "false".
*/ -}}
{{- define "cinder.utils.ceph_resources_backup" -}}
{{- $ceph := contains "cinder.backup.drivers.ceph" .Values.conf.cinder.DEFAULT.backup_driver -}}
{{- printf "%v" (and .Values.manifests.ceph_resources $ceph (not .Values.backup.external_ceph_rbd.enabled)) -}}
{{- end -}}
