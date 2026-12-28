#!/bin/sh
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

# Grafana 13.3+ rejects reusing the password, so reset only on a failed login.

# Prints the login HTTP status (000 if unreachable).
probe_admin_password () {
  printf 'Authorization: Basic %s\n' \
    "$(printf '%s:%s' "${GF_SECURITY_ADMIN_USER}" "${GF_SECURITY_ADMIN_PASSWORD}" | base64 | tr -d '\n')" |
    curl --silent --output /dev/null --write-out '%{http_code}' --header @- \
      "${GRAFANA_URI%/}/api/user"
}

code="$(probe_admin_password)"
if [ "${code}" = "200" ]; then
  echo "The Grafana admin password is already correct, skipping update."
  exit 0
fi
if [ "${code}" != "401" ]; then
  echo "ERROR: the password probe got HTTP ${code} from ${GRAFANA_URI}" >&2
  exit 1
fi

echo "Updating the Grafana admin password"
printf '%s\n' "${GF_SECURITY_ADMIN_PASSWORD}" |
  grafana cli --homepath /usr/share/grafana --config /etc/grafana/grafana.ini \
    admin reset-admin-password --password-from-stdin

# grafana cli exits 0 on errors, so verify.
code="$(probe_admin_password)"
if [ "${code}" != "200" ]; then
  echo "ERROR: the Grafana admin password was NOT updated (HTTP ${code} after the reset)" >&2
  exit 1
fi
echo "The Grafana admin password is updated."
