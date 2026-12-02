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

# Start the identity providers of the keystone federation test, a Kerberos
# KDC and Keycloak, and create the objects the Apache sidecar of
# values_overrides/keystone/federation.yaml reads:
#   Secret keystone-krb5-keytab     keytab of HTTP/<keystone FQDN>
#   ConfigMap keystone-mellon-idp   SAML2 metadata of Keycloak
# Run before keystone is deployed: the keystone-api pod mounts both.
#
# Environment: NAMESPACE, CLUSTER_DOMAIN, IMAGE (an Ubuntu-based image for
# the KDC), ALICE_PASSWORD, FEDERATION_DIR (where kdc.yaml and keycloak.yaml
# are).

set -ex

KEYSTONE_FQDN="keystone-api.${NAMESPACE}.svc.${CLUSTER_DOMAIN}"
KEYCLOAK_URL="http://keycloak.${NAMESPACE}.svc.${CLUSTER_DOMAIN}:8080"

kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

for manifest in kdc keycloak; do
  sed -e "s|@NAMESPACE@|${NAMESPACE}|g" \
      -e "s|@KEYSTONE_FQDN@|${KEYSTONE_FQDN}|g" \
      -e "s|@KEYCLOAK_URL@|${KEYCLOAK_URL}|g" \
      -e "s|@ALICE_PASSWORD@|${ALICE_PASSWORD}|g" \
      -e "s|@IMAGE@|${IMAGE}|g" \
      "${FEDERATION_DIR}/${manifest}.yaml" | kubectl apply -f -
done

kubectl -n "${NAMESPACE}" rollout status deployment/kdc --timeout=600s
kubectl -n "${NAMESPACE}" rollout status deployment/keycloak --timeout=600s

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

kubectl -n "${NAMESPACE}" exec deployment/kdc -- \
  cat /var/lib/krb5kdc/http.keytab > "${WORK}/keytab"
kubectl -n "${NAMESPACE}" create secret generic keystone-krb5-keytab \
  --from-file=keytab="${WORK}/keytab" \
  --dry-run=client -o yaml | kubectl apply -f -

# Through the API server's service proxy, so the node needs no route to the
# Service. Keycloak writes its own URL (--hostname) in the metadata.
kubectl get --raw \
  "/api/v1/namespaces/${NAMESPACE}/services/keycloak:8080/proxy/realms/osh/protocol/saml/descriptor" \
  > "${WORK}/idp-metadata.xml"
grep -q "${KEYCLOAK_URL}/realms/osh" "${WORK}/idp-metadata.xml"
kubectl -n "${NAMESPACE}" create configmap keystone-mellon-idp \
  --from-file=idp-metadata.xml="${WORK}/idp-metadata.xml" \
  --dry-run=client -o yaml | kubectl apply -f -
