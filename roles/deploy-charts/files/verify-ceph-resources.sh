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

# Verify that the CephBlockPool and CephClient custom resources the charts
# render (manifests.ceph_resources) were reconciled in their namespace, that
# every key secret was written next to its CephClient, and that the charts no
# longer run storage-init jobs.
#
# The resources are found by the release_group label every chart puts on them:
# an external CephCluster may bring resources of its own.
#
# Self-skipping, so the playbook can call it unconditionally: a deployment
# whose charts render no Ceph resources exits 0 here.
#
# Usage: verify-ceph-resources.sh [NAMESPACE]

set -euo pipefail

NAMESPACE=${1:-openstack}
TIMEOUT=${TIMEOUT:-600}
GROUPS_TO_CHECK=${GROUPS_TO_CHECK:-"ceph.rook.io"}

resources=()
for group in ${GROUPS_TO_CHECK}; do
  for kind in cephblockpools cephclients; do
    kubectl get crd "${kind}.${group}" > /dev/null 2>&1 || continue
    while read -r name; do
      [ -n "${name}" ] && resources+=("${kind}.${group}/${name}")
    done < <(kubectl -n "${NAMESPACE}" get "${kind}.${group}" \
      -l release_group -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  done
done

if [ "${#resources[@]}" -eq 0 ]; then
  echo "No chart-rendered Ceph resources in ${NAMESPACE}: this deployment"
  echo "creates its pools and users with the storage-init jobs, so there is"
  echo "nothing to verify"
  exit 0
fi

FAIL=0
release_groups=()
deadline=$(( $(date +%s) + TIMEOUT ))
for resource in "${resources[@]}"; do
  release_groups+=("$(kubectl -n "${NAMESPACE}" get "${resource}" -o jsonpath='{.metadata.labels.release_group}')")
  while true; do
    IFS=/ read -r generation observed phase <<< "$(kubectl -n "${NAMESPACE}" get "${resource}" \
      -o jsonpath='{.metadata.generation}/{.status.observedGeneration}/{.status.phase}')"
    if [ "${phase}" == "Ready" ] && [ "${generation}" == "${observed}" ]; then
      echo "PASS: ${resource} is Ready at generation ${generation}"
      break
    fi
    if [ "$(date +%s)" -ge "${deadline}" ]; then
      echo "FAIL: ${resource} is ${phase:-unset} at generation ${observed:-none} of ${generation}"
      kubectl -n "${NAMESPACE}" describe "${resource}" || true
      FAIL=1
      break
    fi
    sleep 5
  done
  case "${resource}" in
    cephclients.*)
      name=${resource##*/}
      secret=$(kubectl -n "${NAMESPACE}" get "${resource}" -o jsonpath='{.spec.secretName}')
      secret=${secret:-rook-ceph-client-${name}}
      if [ -n "$(kubectl -n "${NAMESPACE}" get secret "${secret}" -o jsonpath='{.data.userKey}' 2>/dev/null)" ]; then
        echo "PASS: ${resource} key is in secret ${secret} in ${NAMESPACE}"
      else
        echo "FAIL: ${resource} key secret ${secret} is missing in ${NAMESPACE} or has no userKey"
        FAIL=1
      fi
      ;;
  esac
done

# The point of the resources: a chart that renders them runs no storage-init
# job, so nothing in it needs the administrative key to create pools or users.
for release_group in $(printf '%s\n' "${release_groups[@]}" | sort -u); do
  for job in "${release_group}-storage-init" "${release_group}-backup-storage-init"; do
    if kubectl -n "${NAMESPACE}" get job "${job}" > /dev/null 2>&1; then
      echo "FAIL: ${release_group} renders Ceph resources but still runs ${job}"
      FAIL=1
    else
      echo "PASS: ${release_group} runs no ${job}"
    fi
  done
done

exit "${FAIL}"
