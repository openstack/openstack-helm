#!/bin/bash

# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Check that a helm upgrade restarts the keystone API only when its database
# credentials change. The credentials marker is off by default, so it is
# turned on first, as a deployer does. Then an upgrade with unchanged values
# must leave the deployment alone, and one that rotates the password and
# raises mariadb_db.credentials_revision must roll it and keep keystone
# working.
#
# The roll is checked on its own because the token check alone would pass
# without it: the running API keeps its open database connections across the
# password change, and only fails once it opens new ones.

set -euo pipefail

NAMESPACE=${1:?usage: $0 NAMESPACE CHART_PATH}
CHART=${2:?usage: $0 NAMESPACE CHART_PATH}

api_generation() {
  kubectl --namespace "${NAMESPACE}" get deployment keystone-api \
    --output jsonpath='{.metadata.generation}'
}

echo "Turning on the credentials marker of keystone"
helm upgrade keystone "${CHART}" --namespace "${NAMESPACE}" --reuse-values \
  --set mariadb_db.credentials_marker=true \
  --wait --timeout "${HELM_TIMEOUT:-600s}"

echo "Upgrading keystone with unchanged values"
before=$(api_generation)
helm upgrade keystone "${CHART}" --namespace "${NAMESPACE}" --reuse-values \
  --wait --timeout "${HELM_TIMEOUT:-600s}"
after=$(api_generation)
if [ "${after}" != "${before}" ]; then
  echo "ERROR: an upgrade with unchanged values changed the keystone-api deployment (generation ${before} -> ${after})"
  exit 1
fi

echo "Rotating keystone's database password"
# A rotation raises the credentials revision in the same values, which is
# what rolls the workloads that read the connection snippet.
stamp=$(date +%s)
helm upgrade keystone "${CHART}" --namespace "${NAMESPACE}" --reuse-values \
  --set "endpoints.oslo_db.auth.keystone.password=rotated${stamp}" \
  --set "mariadb_db.credentials_revision=${stamp}" \
  --wait --timeout "${HELM_TIMEOUT:-600s}"
rotated=$(api_generation)
if [ "${rotated}" = "${after}" ]; then
  echo "ERROR: rotating the database password did not roll the keystone-api deployment"
  exit 1
fi

for attempt in $(seq 1 30); do
  if openstack token issue > /dev/null && openstack endpoint list > /dev/null; then
    echo "keystone works on the rotated password"
    exit 0
  fi
  echo "keystone is not working yet, attempt ${attempt}"
  sleep 10
done

echo "ERROR: keystone does not work after its database password was rotated"
exit 1
