#!/usr/bin/env bash
# Offline Ansible execution test for clickhouse_common + clickhouse_topology roles.
# Runs ansible-playbook against an isolated temporary project directory (no Docker needed)
# for initial N=3 generation, scale-out to N=5, and scale-down to N=2 with stale config cleanup.
#
# Usage:
#   ./tests/test_topology_playbook.sh
#
# Example:
#   ./tests/test_topology_playbook.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/clickhouse-topo-test-XXXXXX")"
cleanup() {
  rm -rf "${TEST_TMP}"
}
trap cleanup EXIT

TMP_ANSIBLE_DIR="${TEST_TMP}/ansible_home"
TEST_PROJECT="${TEST_TMP}/project"
mkdir -p "${TMP_ANSIBLE_DIR}/tmp" "${TEST_PROJECT}/config/server"
chmod 0700 "${TMP_ANSIBLE_DIR}" "${TMP_ANSIBLE_DIR}/tmp"

cp "${PROJECT_ROOT}/config/server/common.xml" "${TEST_PROJECT}/config/server/common.xml"

export ANSIBLE_CONFIG="${PROJECT_ROOT}/ansible.cfg"
export ANSIBLE_ROLES_PATH="${PROJECT_ROOT}/ansible/roles"
export ANSIBLE_HOME="${TMP_ANSIBLE_DIR}"
export ANSIBLE_LOCAL_TEMP="${TMP_ANSIBLE_DIR}/tmp"

INV_FILE="${PROJECT_ROOT}/ansible/inventory/local/hosts.yml"

RUNNER_PB="${TEST_TMP}/run_topology.yml"
cat <<'EOF' > "${RUNNER_PB}"
---
- name: Render and verify ClickHouse topology offline
  hosts: clickhouse_hosts
  gather_facts: false
  tasks:
    - name: Load target env defaults
      ansible.builtin.include_role:
        name: clickhouse_common
        tasks_from: load_target_env.yml
    - name: Generate cluster topology
      ansible.builtin.include_role:
        name: clickhouse_topology
    - name: Cleanup stale node configs
      ansible.builtin.include_role:
        name: clickhouse_topology
        tasks_from: cleanup_stale.yml
      when: run_cleanup | default(false) | bool
EOF

pass_count=0

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL [${label}]: expected '${expected}', got '${actual}'" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
}

assert_file_contains() {
  local file="$1"
  local needle="$2"
  local label="$3"
  if ! grep -Fq "${needle}" "${file}"; then
    echo "FAIL [${label}]: '${file}' missing expected text '${needle}'" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
}

assert_file_not_contains() {
  local file="$1"
  local needle="$2"
  local label="$3"
  if grep -Fq "${needle}" "${file}"; then
    echo "FAIL [${label}]: '${file}' unexpectedly contains '${needle}'" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
}

run_topology() {
  local count="$1"
  local do_cleanup="$2"
  ansible-playbook -i "${INV_FILE}" "${RUNNER_PB}" \
    -e "clickhouse_project_dir=${TEST_PROJECT}" \
    -e "topology_node_count=${count}" \
    -e "active_node_count=${count}" \
    -e "run_cleanup=${do_cleanup}" >/dev/null
}

verify_topology_state() {
  local count="$1"
  local gen_dir="${TEST_PROJECT}/generated"
  local cluster_xml="${gen_dir}/config/cluster.xml"
  local nodes_compose="${gen_dir}/docker-compose.nodes.yml"

  assert_eq "$(tr -d '[:space:]' < "${gen_dir}/.node-count")" "${count}" ".node-count == ${count}"
  assert_file_contains "${cluster_xml}" "<ch_cluster>" "cluster.xml cluster name"
  assert_file_contains "${cluster_xml}" '<secret from_env="CLICKHOUSE_CLUSTER_SECRET"/>' "cluster.xml secret"

  local i http_port native_port
  for ((i = 1; i <= count; i++)); do
    http_port=$((8123 + i - 1))
    native_port=$((9000 + i - 1))

    assert_file_contains "${cluster_xml}" "<host>clickhouse-node-${i}</host>" "cluster.xml node-${i}"
    assert_file_contains "${gen_dir}/config/node-${i}/node.xml" "<interserver_http_host>clickhouse-node-${i}</interserver_http_host>" "node-${i} interserver"
    assert_file_contains "${gen_dir}/config/node-${i}/node.xml" "<replica>clickhouse-node-${i}</replica>" "node-${i} replica"

    if ! cmp -s "${PROJECT_ROOT}/config/server/common.xml" "${gen_dir}/config/node-${i}/common.xml"; then
      echo "FAIL [node-${i}/common.xml]: differs from config/server/common.xml" >&2
      exit 1
    fi
    if ! cmp -s "${cluster_xml}" "${gen_dir}/config/node-${i}/cluster.xml"; then
      echo "FAIL [node-${i}/cluster.xml]: differs from generated/config/cluster.xml" >&2
      exit 1
    fi
    pass_count=$((pass_count + 2))

    assert_file_contains "${nodes_compose}" "clickhouse-node-${i}:" "compose service node-${i}"
    assert_file_contains "${nodes_compose}" "\"${http_port}:8123\"" "compose HTTP port ${http_port}"
    assert_file_contains "${nodes_compose}" "\"${native_port}:9000\"" "compose Native port ${native_port}"
    assert_file_contains "${nodes_compose}" "clickhouse_node_${i}_data:" "compose volume node-${i}"
  done

  assert_file_not_contains "${cluster_xml}" "<host>clickhouse-node-$((count + 1))</host>" "no extra replica in cluster.xml"
  assert_file_not_contains "${nodes_compose}" "clickhouse-node-$((count + 1)):" "no extra service in compose"
}

echo "=== [1/3] Generating topology for N=3 ==="
run_topology 3 false
verify_topology_state 3
echo "OK: N=3 topology verified"

echo "=== [2/3] Scaling out topology to N=5 ==="
run_topology 5 false
verify_topology_state 5
echo "OK: N=5 topology verified"

echo "=== [3/3] Scaling down topology to N=2 with stale directory cleanup ==="
run_topology 2 true
verify_topology_state 2
for stale in 3 4 5; do
  if [[ -d "${TEST_PROJECT}/generated/config/node-${stale}" ]]; then
    echo "FAIL [cleanup]: stale directory generated/config/node-${stale} still exists" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
done
echo "OK: N=2 topology and stale cleanup verified"

echo "PASS: test_topology_playbook.sh (${pass_count} checks passed)"
