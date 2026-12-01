#!/usr/bin/env bash
# create-tenant-admission-policy.sh
#
# Installs the global ValidatingAdmissionPolicy and bindings on the platform cluster
# to enforce namespace-account alignment and prevent cross-namespace CDI disk cloning.
#
# Usage:
#   create-tenant-admission-policy.sh [--deny] [--context <ctx>] [--dry-run] [--wait]
#   create-tenant-admission-policy.sh --remove [--context <ctx>]
#       (--remove deletes the hub objects; the policy has no prune, so delete the
#        ValidatingAdmissionPolicy and binding "tenant-workload-isolation" on the spoke too)
set -euo pipefail

NS="sov-core-storage"
SET="platform"
POL="tenant-workload-isolation"
ACTIONS='["Warn", "Audit"]'
CTX=""
DRY=0
WAIT=0
REMOVE=0

usage() {
  sed -n '/^# Usage:/,/^# Examples:/p' "$0" | sed 's/^# \{0,2\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --deny)           ACTIONS='["Deny", "Audit"]'; shift ;;
    --namespace|-n)   NS="$2"; shift 2 ;;
    --cluster-set)    SET="$2"; shift 2 ;;
    --context)        CTX="$2"; shift 2 ;;
    --dry-run)        DRY=1; shift ;;
    --wait)           WAIT=1; shift ;;
    --remove)         REMOVE=1; shift ;;
    -h|--help)        usage ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

oc_() {
  if [ -n "$CTX" ]; then
    oc --context "$CTX" "$@"
  else
    oc "$@"
  fi
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

if [ "$REMOVE" = 1 ]; then
  oc_ -n "$NS" delete placementbinding "$POL" --ignore-not-found
  oc_ -n "$NS" delete placement "$POL" --ignore-not-found
  oc_ -n "$NS" delete policy "$POL" --ignore-not-found
  echo "Hub admission policy removed. Delete ValidatingAdmissionPolicy/Binding $POL on the platform cluster as well."
  exit 0
fi

oc_ -n "$NS" get managedclustersetbinding "$SET" >/dev/null 2>&1 \
  || die "ManagedClusterSet '$SET' is not bound in '$NS' (cannot place policies there)"

MANIFEST=$(cat <<EOF
apiVersion: cluster.open-cluster-management.io/v1beta1
kind: Placement
metadata:
  name: ${POL}
  namespace: ${NS}
spec:
  clusterSets: ["${SET}"]
  tolerations:
  - {key: cluster.open-cluster-management.io/unreachable, operator: Exists}
  - {key: cluster.open-cluster-management.io/unavailable, operator: Exists}
---
apiVersion: policy.open-cluster-management.io/v1
kind: PlacementBinding
metadata:
  name: ${POL}
  namespace: ${NS}
placementRef: {apiGroup: cluster.open-cluster-management.io, kind: Placement, name: ${POL}}
subjects:
- {apiGroup: policy.open-cluster-management.io, kind: Policy, name: ${POL}}
---
apiVersion: policy.open-cluster-management.io/v1
kind: Policy
metadata:
  name: ${POL}
  namespace: ${NS}
spec:
  remediationAction: enforce
  disabled: false
  policy-templates:
  - objectDefinition:
      apiVersion: policy.open-cluster-management.io/v1
      kind: ConfigurationPolicy
      metadata:
        name: ${POL}
      spec:
        remediationAction: enforce
        severity: high
        object-templates:
        - complianceType: musthave
          objectDefinition:
            apiVersion: admissionregistration.k8s.io/v1
            kind: ValidatingAdmissionPolicy
            metadata:
              name: ${POL}
            spec:
              failurePolicy: Fail
              matchConstraints:
                resourceRules:
                - apiGroups: ["kubevirt.io"]
                  apiVersions: ["*"]
                  operations: ["CREATE", "UPDATE"]
                  resources: ["virtualmachines"]
                - apiGroups: ["cdi.kubevirt.io"]
                  apiVersions: ["*"]
                  operations: ["CREATE", "UPDATE"]
                  resources: ["datavolumes"]
              validations:
              - expression: >-
                  namespaceObject.metadata.name.startsWith('openshift-') ||
                  namespaceObject.metadata.name.startsWith('kube-') ||
                  (has(object.metadata.labels) &&
                   'sovereign.cloud.ibm.com/account-id' in object.metadata.labels &&
                   has(namespaceObject.metadata.labels) &&
                   'sovereign.cloud.ibm.com/account-id' in namespaceObject.metadata.labels &&
                   object.metadata.labels['sovereign.cloud.ibm.com/account-id'] ==
                     namespaceObject.metadata.labels['sovereign.cloud.ibm.com/account-id'])
                messageExpression: >-
                  object.kind + ' ' + object.metadata.name + ' must carry label sovereign.cloud.ibm.com/account-id ' +
                  'equal to the one on namespace ' + namespaceObject.metadata.name
                reason: Forbidden
              - expression: >-
                  namespaceObject.metadata.name.startsWith('openshift-') ||
                  namespaceObject.metadata.name.startsWith('kube-') ||
                  (object.kind == 'DataVolume' &&
                   (!has(object.spec.source) || !has(object.spec.source.pvc) ||
                    object.spec.source.pvc.namespace == object.metadata.namespace)) ||
                  (object.kind == 'VirtualMachine' &&
                   (!has(object.spec.dataVolumeTemplates) ||
                    object.spec.dataVolumeTemplates.all(t,
                      !has(t.spec.source) || !has(t.spec.source.pvc) ||
                      t.spec.source.pvc.namespace == object.metadata.namespace)))
                messageExpression: >-
                  object.kind + ' ' + object.metadata.name + ' may only clone from a PVC in its own namespace'
                reason: Forbidden
        - complianceType: musthave
          objectDefinition:
            apiVersion: admissionregistration.k8s.io/v1
            kind: ValidatingAdmissionPolicyBinding
            metadata:
              name: ${POL}
            spec:
              policyName: ${POL}
              validationActions: ${ACTIONS}
EOF
)

echo "Policy:  ${NS}/${POL} on ManagedClusterSet ${SET}"
echo "Actions: ${ACTIONS}"
if [ "$DRY" = 1 ]; then
  printf '%s\n' "$MANIFEST"
  exit 0
fi

printf '%s\n' "$MANIFEST" | oc_ apply -f -
echo "Admission policy applied to hub."

if [ "$WAIT" = 1 ]; then
  echo "Waiting for ${POL} to become Compliant (max 5 min)..."
  for _ in $(seq 1 30); do
    S=$(oc_ -n "$NS" get policy "$POL" -o jsonpath='{.status.compliant}' 2>/dev/null || true)
    echo "  ${POL}: ${S:-pending}"
    [ "$S" = "Compliant" ] && exit 0
    sleep 10
  done
  die "timed out; check: oc -n $NS get policy $POL -o yaml"
fi
