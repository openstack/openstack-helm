#!/bin/bash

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

set -ex

failed=0

# Create the segment, or update its recovery method and description.
# Lookups are plain assignments so set -e stops on an API, auth or TLS
# error with the client's message instead of treating it as "missing".
reconcile_segment() {
  local segment="$1" method="$2" service_type="$3" description="$4" current
  current=$(openstack segment list -f value -c name)
  if ! grep -Fxq "${segment}" <<< "${current}"; then
    openstack segment create ${description:+--description "${description}"} \
      "${segment}" "${method}" "${service_type}"
    return
  fi
  current=$(openstack segment show "${segment}" -f value -c recovery_method)
  if [ "${current}" != "${method}" ]; then
    openstack segment update --recovery_method "${method}" "${segment}"
  fi
  if [ -n "${description}" ]; then
    current=$(openstack segment show "${segment}" -f value -c description)
    if [ "${current}" != "${description}" ]; then
      openstack segment update --description "${description}" "${segment}"
    fi
  fi
}

# Remove the segment's hosts that are not in the given list. masakari-api
# refuses the delete (409) while the segment is recovering a host; leave it
# for the next run. Any other failure fails the Job at the end.
remove_unlisted() {
  local segment="$1" host current out
  shift
  current=$(openstack segment host list "${segment}" -f value -c name)
  for host in ${current}; do
    if ! printf '%s\n' "$@" | grep -Fxq "${host}"; then
      if ! out=$(openstack segment host delete "${segment}" "${host}" 2>&1); then
        echo "${out}"
        if grep -q "409" <<< "${out}"; then
          echo "Could not remove ${host} from ${segment}, retrying on the next run"
        else
          echo "Could not remove ${host} from ${segment}"
          failed=1
        fi
      fi
    fi
  done
}

# Add the host to the segment, or update its reserved flag, type and
# control attributes. A host that can't be added fails the Job at the end,
# so it is retried.
ensure_host() {
  local segment="$1" host="$2" reserved="$3" host_type="$4" control="$5" current
  # The client only takes True or False.
  [ "${reserved,,}" = true ] && reserved=True || reserved=False
  current=$(openstack segment host list "${segment}" -f value -c name)
  if ! grep -Fxq "${host}" <<< "${current}"; then
    openstack segment host create --reserved "${reserved}" \
      "${host}" "${host_type}" "${control}" "${segment}" || {
        echo "Could not add ${host} to ${segment}"
        failed=1
      }
    return
  fi
  current=$(openstack segment host show "${segment}" "${host}" -f json \
    -c reserved -c type -c control_attributes)
  current=$(python3 -c \
    'import json,sys; h=json.load(sys.stdin); print("%s|%s|%s" % (str(h["reserved"]).lower(), h["type"], h["control_attributes"]))' \
    <<< "${current}")
  if [ "${current}" != "${reserved,,}|${host_type}|${control}" ]; then
    openstack segment host update --reserved "${reserved}" --type "${host_type}" \
      --control_attributes "${control}" "${segment}" "${host}"
  fi
}

{{- $segments := .Values.bootstrap.structured.segments | default dict }}

# Segments first, then removals across all segments, then additions, so a
# host can move between segments (host names are unique across segments).
{{- range $key, $segment := $segments }}
{{- if ne (toString $segment.enabled) "false" }}
reconcile_segment {{ $segment.name | default $key | quote }} \
  {{ $segment.recovery_method | default "auto" | quote }} \
  {{ $segment.service_type | default "COMPUTE" | quote }} \
  {{ $segment.description | default "" | quote }}
{{- end }}
{{- end }}

{{- range $key, $segment := $segments }}
{{- if and (ne (toString $segment.enabled) "false") $segment.remove_unlisted_hosts }}
remove_unlisted {{ $segment.name | default $key | quote }}
{{- range $segment.hosts }}{{ if kindIs "map" . }} {{ .name | quote }}{{ else }} {{ . | quote }}{{ end }}{{ end }}
{{- end }}
{{- end }}

{{- range $key, $segment := $segments }}
{{- if ne (toString $segment.enabled) "false" }}
{{- $name := $segment.name | default $key }}
{{- $type := $segment.host_type | default "COMPUTE" }}
{{- $control := $segment.control_attributes | default "SSH" }}
{{- range $segment.hosts }}
{{- if kindIs "map" . }}
ensure_host {{ $name | quote }} {{ .name | quote }} {{ .reserved | default false | quote }} {{ .type | default $type | quote }} {{ .control_attributes | default $control | quote }}
{{- else }}
ensure_host {{ $name | quote }} {{ . | quote }} "false" {{ $type | quote }} {{ $control | quote }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{ .Values.bootstrap.script | default "" }}

exit ${failed}
