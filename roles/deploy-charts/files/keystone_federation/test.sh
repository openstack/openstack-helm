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

# Run federation_test.py in a pod: it must reach keystone, the KDC and
# Keycloak by their in-cluster names, the same names that are in the
# Kerberos service principal and in the SAML2 metadata.
#
# Environment: NAMESPACE, CLUSTER_DOMAIN, IMAGE (an Ubuntu image),
# ALICE_PASSWORD, FEDERATION_DIR (where federation_test.py is).

set -ex

POD=keystone-federation-test
KEYCLOAK_ENTITY_ID="http://keycloak.${NAMESPACE}.svc.${CLUSTER_DOMAIN}:8080/realms/osh"

kubectl -n "${NAMESPACE}" delete pod "${POD}" --ignore-not-found --wait
kubectl -n "${NAMESPACE}" create configmap keystone-federation-test \
  --from-file=federation_test.py="${FEDERATION_DIR}/federation_test.py" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
  namespace: ${NAMESPACE}
spec:
  restartPolicy: Never
  containers:
    - name: test
      image: ${IMAGE}
      securityContext:
        runAsUser: 0
      command:
        - bash
        - -ec
        - |
          export DEBIAN_FRONTEND=noninteractive
          apt-get update
          apt-get install -y --no-install-recommends krb5-user curl python3-requests
          exec python3 /opt/test/federation_test.py
      env:
        - name: KDC_HOST
          value: kdc.${NAMESPACE}.svc.${CLUSTER_DOMAIN}
        - name: KEYCLOAK_ENTITY_ID
          value: ${KEYCLOAK_ENTITY_ID}
        - name: ALICE_PASSWORD
          value: ${ALICE_PASSWORD}
      envFrom:
        - secretRef:
            name: keystone-keystone-admin
      volumeMounts:
        - name: test
          mountPath: /opt/test
        - name: ca
          mountPath: /etc/ssl/certs/openstack-helm.crt
          subPath: ca.crt
  volumes:
    - name: test
      configMap:
        name: keystone-federation-test
    - name: ca
      secret:
        secretName: keystone-tls-api
EOF

set +x
phase=Pending
for _ in $(seq 1 180); do
  phase=$(kubectl -n "${NAMESPACE}" get pod "${POD}" -o jsonpath='{.status.phase}')
  case "${phase}" in
    Succeeded|Failed) break ;;
  esac
  sleep 5
done
set -x
kubectl -n "${NAMESPACE}" logs "${POD}" || true
if [ "${phase}" != Succeeded ]; then
  kubectl -n "${NAMESPACE}" describe pod "${POD}" || true
  kubectl -n "${NAMESPACE}" logs deployment/keystone-api -c apache --tail=100 || true
  exit 1
fi
