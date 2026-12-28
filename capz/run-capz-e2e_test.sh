#!/bin/bash

# Tests for the role assignment and cleanup logic in run-capz-e2e.sh. They source the script, replace
# az with a stub that records each call, and check which roles are granted at which scopes and which
# role assignments and resource groups cleanup deletes. Nothing here talks to Azure.
#
# Usage: ./capz/run-capz-e2e_test.sh

# The test bodies below are single-quoted on purpose: they are evaluated later, inside the harness.
# shellcheck disable=SC2016

set -o nounset
set -o pipefail

TEST_SCRIPT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TARGET_SCRIPT="${TEST_SCRIPT_ROOT}/run-capz-e2e.sh"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "${WORK_DIR}"' EXIT

SUB="00000000-0000-0000-0000-000000000000"
USER_IDENTITY_ID="/subscriptions/${SUB}/resourceGroups/MC_capz-conf-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/capz-conf-test-agentpool"

failures=0
passes=0

# The az stub. Role assignments it creates are recorded as "role|scope" in $STUB_STATE/assigned, and
# every other call it gets is recorded as one line in $STUB_STATE/calls.
#   AZ_EXISTING_GROUPS: space-separated resource groups that "az group exists" reports as present.
#   AZ_FAIL_ROLE:       role whose assignment always fails.
#   AZ_FAIL_FIRST:      number of role assignment calls that fail before any succeeds.
#   AZ_LOCKED:          when "true", "az lock list" reports a CanNotDelete lock.
#   AZ_FAIL_CMD:        calls starting with these words fail (after being recorded).
mkdir -p "${WORK_DIR}/bin"
cat > "${WORK_DIR}/bin/az" <<'EOF'
#!/bin/bash
set -o nounset
state="${STUB_STATE:?}"
if [[ "$1 $2 ${3:-}" == "role assignment create" ]]; then
    role="" scope=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --role) role="$2"; shift ;;
            --scope) scope="$2"; shift ;;
        esac
        shift
    done
    attempts=$(( $(cat "${state}/create_attempts" 2>/dev/null || echo 0) + 1 ))
    echo "${attempts}" > "${state}/create_attempts"
    if [[ "${role}" == "${AZ_FAIL_ROLE:-}" ]] || [[ ${attempts} -le ${AZ_FAIL_FIRST:-0} ]]; then
        echo "ERROR: simulated failure" >&2
        exit 1
    fi
    echo "${role}|${scope}" >> "${state}/assigned"
    echo "{\"id\": \"/assignments/${attempts}\"}"
    exit 0
fi
echo "$*" >> "${state}/calls"
if [[ -n "${AZ_FAIL_CMD:-}" && "$*" == "${AZ_FAIL_CMD}"* ]]; then
    echo "ERROR: simulated failure" >&2
    exit 1
fi
case "$1 $2" in
    "group exists")
        for g in ${AZ_EXISTING_GROUPS:-}; do
            if [[ "$4" == "${g}" ]]; then echo true; exit 0; fi
        done
        echo false ;;
    "lock list")
        if [[ "${AZ_LOCKED:-}" == "true" ]]; then echo '[{"level": "CanNotDelete"}]'; else echo '[]'; fi ;;
esac
exit 0
EOF
chmod +x "${WORK_DIR}/bin/az"
cat > "${WORK_DIR}/bin/kubectl" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${WORK_DIR}/bin/kubectl"

# The harness sources run-capz-e2e.sh with the script's usual shell options, replaces the functions
# that would sleep, log or call out to other repositories, and evaluates one test body.
cat > "${WORK_DIR}/harness.sh" <<'EOF'
#!/bin/bash
# shellcheck source=/dev/null
source "$1" >/dev/null
set -o errexit -o nounset -o pipefail
sleep() { :; }
log() { :; }
capz::util::should_build_kubernetes() { echo false; }
export AZURE_SUBSCRIPTION_ID="${TEST_SUB}" AZURE_LOCATION=westus2 CLUSTER_NAME=capz-conf-test
export USER_IDENTITY="${TEST_USER_IDENTITY}" GMSA="" SKIP_LOG_COLLECTION=true
eval "$2"
EOF

# run_case runs a test body in a fresh bash process with the stubs on PATH, and stores the stub's
# records under $WORK_DIR/<name>.
run_case() {
    local name="$1" body="$2"
    local state="${WORK_DIR}/${name}"
    mkdir -p "${state}"
    STUB_STATE="${state}" PATH="${WORK_DIR}/bin:${PATH}" GOPATH="${WORK_DIR}/gopath" \
        CAPZ_DIR="${WORK_DIR}" AZURE_CLOUD_PROVIDER_ROOT="${WORK_DIR}" \
        TEST_SUB="${SUB}" TEST_USER_IDENTITY="${USER_IDENTITY_ID}" \
        bash "${WORK_DIR}/harness.sh" "${TARGET_SCRIPT}" "${body}" > "${state}/output" 2>&1
    echo $? > "${state}/rc"
}

check() {
    local description="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        passes=$((passes + 1))
    else
        failures=$((failures + 1))
        printf 'FAIL: %s\n  expected:\n%s\n  actual:\n%s\n' "${description}" "${expected}" "${actual}"
    fi
}

assigned() { cat "${WORK_DIR}/$1/assigned" 2>/dev/null || true; }
rc() { cat "${WORK_DIR}/$1/rc"; }
# calls_matching prints the stub's recorded calls that start with the given words.
calls_matching() { grep "^$2" "${WORK_DIR}/$1/calls" 2>/dev/null || true; }

RG_SCOPE="/subscriptions/${SUB}/resourceGroups"
CI_IDENTITIES="${RG_SCOPE}/capz-ci/providers/Microsoft.ManagedIdentity/userAssignedIdentities"
DELETE_FLAGS="--no-wait -y --force-deletion-types=Microsoft.Compute/virtualMachines --force-deletion-types=Microsoft.Compute/virtualMachineScaleSets"

# --- MANAGEMENT_IDENTITY_ROLE_SCOPE defaults, overrides and validation ---

run_case scope-default 'unset MANAGEMENT_IDENTITY_ROLE_SCOPE; set_management_identity_role_scope; echo "scope=${MANAGEMENT_IDENTITY_ROLE_SCOPE}"'
check "no post command defaults to resource-group" "scope=resource-group" "$(cat "${WORK_DIR}/scope-default/output")"

run_case scope-post-command 'unset MANAGEMENT_IDENTITY_ROLE_SCOPE; set_management_identity_role_scope make e2e-test; echo "scope=${MANAGEMENT_IDENTITY_ROLE_SCOPE}"'
check "a post command defaults to subscription" "scope=subscription" "$(cat "${WORK_DIR}/scope-post-command/output")"

run_case scope-override-rg 'MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group; set_management_identity_role_scope make e2e-test; echo "scope=${MANAGEMENT_IDENTITY_ROLE_SCOPE}"'
check "explicit resource-group wins over a post command" "scope=resource-group" "$(cat "${WORK_DIR}/scope-override-rg/output")"

run_case scope-override-sub 'MANAGEMENT_IDENTITY_ROLE_SCOPE=subscription; set_management_identity_role_scope; echo "scope=${MANAGEMENT_IDENTITY_ROLE_SCOPE}"'
check "explicit subscription wins without a post command" "scope=subscription" "$(cat "${WORK_DIR}/scope-override-sub/output")"

run_case scope-invalid 'MANAGEMENT_IDENTITY_ROLE_SCOPE=everything; set_management_identity_role_scope; echo "should not get here"'
check "an invalid scope fails" "1" "$(rc scope-invalid)"
check "an invalid scope fails before anything runs" "" "$(grep 'should not get here' "${WORK_DIR}/scope-invalid/output")"

# The script itself rejects an invalid scope before installing the cleanup trap, so nothing is deleted.
mkdir -p "${WORK_DIR}/script-invalid"
STUB_STATE="${WORK_DIR}/script-invalid" PATH="${WORK_DIR}/bin:${PATH}" GOPATH="${WORK_DIR}/gopath" \
    CAPZ_DIR="${WORK_DIR}" AZURE_CLOUD_PROVIDER_ROOT="${WORK_DIR}" CLUSTER_NAME=capz-conf-test \
    MANAGEMENT_IDENTITY_ROLE_SCOPE=everything bash "${TARGET_SCRIPT}" > "${WORK_DIR}/script-invalid/output" 2>&1
check "running the script with an invalid scope exits non-zero" "1" "$?"
check "running the script with an invalid scope makes no az calls" "" "$(cat "${WORK_DIR}/script-invalid/calls" 2>/dev/null)"

# --- Roles granted ---

run_case roles-default 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZ_EXISTING_GROUPS=capz-conf-test; assign_management_identity_roles obj-id'
check "resource-group mode succeeds" "0" "$(rc roles-default)"
check "resource-group mode grants exactly these roles" "Contributor|${RG_SCOPE}/capz-conf-test
Managed Identity Operator|${USER_IDENTITY_ID}
Reader|/subscriptions/${SUB}" "$(assigned roles-default)"
check "resource-group mode creates no resource group when it exists" "" "$(calls_matching roles-default 'group create')"

run_case roles-gmsa 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZ_EXISTING_GROUPS=capz-conf-test GMSA=true GMSA_NODE_RG=gmsa-dc-123 CI_RG=capz-ci; assign_management_identity_roles obj-id'
check "gMSA mode succeeds" "0" "$(rc roles-gmsa)"
check "gMSA mode also grants the VNet peering and both gMSA identities" "Contributor|${RG_SCOPE}/capz-conf-test
Managed Identity Operator|${USER_IDENTITY_ID}
Network Contributor|${RG_SCOPE}/gmsa-dc-123
Managed Identity Operator|${CI_IDENTITIES}/cloud-provider-user-identity
Managed Identity Operator|${CI_IDENTITIES}/gmsa-user-identity
Reader|/subscriptions/${SUB}" "$(assigned roles-gmsa)"

run_case roles-subscription 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=subscription; assign_management_identity_roles obj-id; printenv assignmentId'
check "subscription mode grants only Contributor on the subscription" "Contributor|/subscriptions/${SUB}" "$(assigned roles-subscription)"
check "subscription mode still exports assignmentId to child processes" "/assignments/1" "$(cat "${WORK_DIR}/roles-subscription/output")"

run_case roles-retry 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZ_EXISTING_GROUPS=capz-conf-test AZ_FAIL_FIRST=2; assign_management_identity_roles obj-id'
check "a role assignment that fails twice is retried and succeeds" "0" "$(rc roles-retry)"
check "retries still grant each role once" "3" "$(assigned roles-retry | wc -l | tr -d ' ')"

# --- Cleanup ---

run_case cleanup-normal 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZ_EXISTING_GROUPS=capz-conf-test; trap run_capz_e2e_cleanup EXIT; assign_management_identity_roles obj-id'
check "cleanup deletes every role assignment it made" "role assignment delete --ids /assignments/1
role assignment delete --ids /assignments/2
role assignment delete --ids /assignments/3" "$(calls_matching cleanup-normal 'role assignment delete')"
check "cleanup deletes a reused management cluster's resource group once roles were granted, as before" "group delete --name capz-conf-test ${DELETE_FLAGS}" "$(calls_matching cleanup-normal 'group delete')"

run_case cleanup-exhausted 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZURE_RESOURCE_GROUP=capz-conf-test-workload AZ_EXISTING_GROUPS=capz-conf-test AZ_FAIL_ROLE=Reader; trap run_capz_e2e_cleanup EXIT; assign_management_identity_roles obj-id; echo "should not get here"'
check "running out of retries fails the run" "1" "$(rc cleanup-exhausted)"
check "running out of retries stops before anything after it" "" "$(grep 'should not get here' "${WORK_DIR}/cleanup-exhausted/output")"
check "running out of retries makes 30 attempts" "32" "$(cat "${WORK_DIR}/cleanup-exhausted/create_attempts")"
check "a workload resource group that didn't exist is created" "group create --name capz-conf-test-workload --location westus2" \
    "$(calls_matching cleanup-exhausted 'group create' | sed 's/ --tags.*//')"
check "after a failure, cleanup deletes the assignments that succeeded" "role assignment delete --ids /assignments/1
role assignment delete --ids /assignments/2" "$(calls_matching cleanup-exhausted 'role assignment delete')"
check "after a failure, cleanup deletes the cluster's and the created workload resource group" "group delete --name capz-conf-test ${DELETE_FLAGS}
group delete --name capz-conf-test-workload ${DELETE_FLAGS}" "$(calls_matching cleanup-exhausted 'group delete')"

run_case cleanup-existing-workload-rg 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZURE_RESOURCE_GROUP=caller-rg AZ_EXISTING_GROUPS="capz-conf-test caller-rg"; trap run_capz_e2e_cleanup EXIT; assign_management_identity_roles obj-id'
check "an existing workload resource group is not created" "" "$(calls_matching cleanup-existing-workload-rg 'group create')"
check "an existing workload resource group is not deleted" "group delete --name capz-conf-test ${DELETE_FLAGS}" "$(calls_matching cleanup-existing-workload-rg 'group delete')"

run_case cleanup-locked 'export MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZ_EXISTING_GROUPS=capz-conf-test AZ_LOCKED=true; trap run_capz_e2e_cleanup EXIT; assign_management_identity_roles obj-id'
check "a locked resource group keeps its role assignments" "" "$(calls_matching cleanup-locked 'role assignment delete')"
check "a locked resource group still gets a delete request, as before" "group delete --name capz-conf-test ${DELETE_FLAGS}" "$(calls_matching cleanup-locked 'group delete')"

run_case cleanup-skip-create 'export SKIP_CREATE=true; trap run_capz_e2e_cleanup EXIT; true'
check "SKIP_CREATE=true cleanup succeeds" "0" "$(rc cleanup-skip-create)"
check "SKIP_CREATE=true leaves the existing cluster's resource group alone" "" "$(calls_matching cleanup-skip-create 'group delete')"
check "SKIP_CREATE=true deletes no role assignments" "" "$(calls_matching cleanup-skip-create 'role assignment delete')"

run_case cleanup-skip-create-gmsa 'export SKIP_CREATE=true GMSA=true GMSA_NODE_RG=gmsa-dc-123 GMSA_ID=123 CI_RG=capz-ci GMSA_KEYVAULT_URL=https://capz-ci-gmsa-community.vault.azure.net; trap run_capz_e2e_cleanup EXIT; true'
check "SKIP_CREATE=true still deletes the gMSA domain this run created" "group delete --name gmsa-dc-123 ${DELETE_FLAGS}" "$(calls_matching cleanup-skip-create-gmsa 'group delete')"

run_case cleanup-gmsa-not-started 'export GMSA=true; trap run_capz_e2e_cleanup EXIT; true'
check "cleanup succeeds when the run failed before creating the gMSA domain" "0" "$(rc cleanup-gmsa-not-started)"
check "a run that failed before creating or using anything deletes nothing" "" "$(calls_matching cleanup-gmsa-not-started 'group delete')"

# Management resource group ownership, through create_cluster: the VNet lookup after getting the
# management cluster's credentials fails, before any role is granted.
CREATE_ENV='export KUBERNETES_VERSION=latest TEMPLATE=windows-ci.yaml IS_PRESUBMIT=false MGMT_K8S_VERSION=1.34 AZ_FAIL_CMD="network vnet list"'

run_case early-failure-existing-rg "${CREATE_ENV}"' AZ_EXISTING_GROUPS=capz-conf-test; trap run_capz_e2e_cleanup EXIT; create_cluster'
check "a run that fails early on a reused management cluster fails" "1" "$(rc early-failure-existing-rg)"
check "a run that fails early on a reused management cluster gets that far" "network vnet list" "$(calls_matching early-failure-existing-rg 'network vnet list' | cut -d' ' -f1-3)"
check "a run that fails early leaves a management resource group it didn't create alone" "" "$(calls_matching early-failure-existing-rg 'group delete')"

run_case early-failure-new-rg "${CREATE_ENV}"'; trap run_capz_e2e_cleanup EXIT; create_cluster'
check "a run that fails early on a new management cluster fails" "1" "$(rc early-failure-new-rg)"
check "a run that fails early deletes the management resource group it created" "group delete --name capz-conf-test ${DELETE_FLAGS}" "$(calls_matching early-failure-new-rg 'group delete')"

run_case cleanup-skip 'export SKIP_CLEANUP=true MANAGEMENT_IDENTITY_ROLE_SCOPE=resource-group AZ_EXISTING_GROUPS=capz-conf-test; trap run_capz_e2e_cleanup EXIT; assign_management_identity_roles obj-id'
check "SKIP_CLEANUP=true deletes nothing" "" "$(calls_matching cleanup-skip 'role assignment delete'; calls_matching cleanup-skip 'group delete')"

echo "${passes} passed, ${failures} failed"
[[ ${failures} -eq 0 ]]
