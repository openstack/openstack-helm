#!/bin/bash

#    Licensed under the Apache License, Version 2.0 (the "License"); you may
#    not use this file except in compliance with the License. You may obtain
#    a copy of the License at
#
#         http://www.apache.org/licenses/LICENSE-2.0
#
#    Unless required by applicable law or agreed to in writing, software
#    distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
#    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
#    License for the specific language governing permissions and limitations
#    under the License.

# Check that the identity controller in NAMESPACE creates the identity
# resources of a chart in a Keystone that it reaches only through the
# public endpoint. The resources are the ones the placement chart renders,
# without the rest of the chart, which needs a database.
set -xe

: "${NAMESPACE:?}" "${PLACEMENT_CHART:?}" "${OS_CLOUD:?}"

helm template placement "${PLACEMENT_CHART}" \
    --namespace "${NAMESPACE}" \
    --set manifests.identity_entities=true \
    --set manifests.job_ks_user=false \
    --set manifests.job_ks_service=false \
    --set manifests.job_ks_endpoints=false \
    --show-only templates/identity-entities.yaml \
    --show-only templates/secret-keystone.yaml \
  | kubectl apply --namespace "${NAMESPACE}" -f -

# The kinds placement renders: every kind but Group.
for kind in domains projects roles users roleassignments services endpoints; do
  kubectl wait --namespace "${NAMESPACE}" --for=condition=Ready \
      --timeout=300s "${kind}.keystone.osh.openstack.org" --all
done

# Read everything back from Keystone with the admin client, which knows
# nothing about the custom resources.
openstack user show --domain service placement
roles=$(openstack role assignment list --names \
    --user placement --user-domain service \
    --project service --project-domain service \
    -f value -c Role | sort | xargs)
test "${roles}" = "admin member"

openstack service show placement
interfaces=$(openstack endpoint list --service placement --region RegionOne \
    -f value -c Interface | sort | xargs)
test "${interfaces}" = "admin internal public"

# The user logs in with the password from the secret the chart rendered.
password=$(kubectl get secret --namespace "${NAMESPACE}" \
    placement-keystone-user -o jsonpath='{.data.OS_PASSWORD}' | base64 -d)
openstack \
    --os-username placement --os-user-domain-name service \
    --os-password "${password}" \
    --os-project-name service --os-project-domain-name service \
    token issue -f value -c id
