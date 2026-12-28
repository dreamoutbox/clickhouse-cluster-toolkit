#!/usr/bin/env bash
# Offline static & Ansible syntax verification for playbooks, inventories, shell scripts, and Python helpers.
# Runs ansible-inventory, ansible-playbook --syntax-check (for both local and vps inventories),
# bash -n across scripts/ and tests/, python3 -B -m py_compile, and external-collection checks.
#
# Usage:
#   ./tests/test_ansible_syntax.sh
#
# Example:
#   ./tests/test_ansible_syntax.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TMP_ANSIBLE_DIR="${TMPDIR:-/tmp}/clickhouse-ansible-syntax-$(id -u)"
mkdir -p "${TMP_ANSIBLE_DIR}/tmp"
chmod 0700 "${TMP_ANSIBLE_DIR}" "${TMP_ANSIBLE_DIR}/tmp"

export ANSIBLE_CONFIG="${PROJECT_ROOT}/ansible.cfg"
export ANSIBLE_HOME="${TMP_ANSIBLE_DIR}"
export ANSIBLE_LOCAL_TEMP="${TMP_ANSIBLE_DIR}/tmp"
export PYTHONPYCACHEPREFIX="${TMP_ANSIBLE_DIR}/pycache"

pass_count=0

assert_file_exists() {
  local path="$1"
  if [[ ! -f "${path}" ]]; then
    echo "FAIL: Missing required file: ${path}" >&2
    exit 1
  fi
}

echo "=== [1/5] Checking required Ansible config, inventories, and playbooks ==="
assert_file_exists "${PROJECT_ROOT}/ansible.cfg"

inventories=(
  "${PROJECT_ROOT}/ansible/inventory/local/hosts.yml"
  "${PROJECT_ROOT}/ansible/inventory/vps/hosts.yml"
)
for inv in "${inventories[@]}"; do
  assert_file_exists "${inv}"
done

expected_playbooks=(
  bootstrap_vps.yml
  compose_up.yml
  compose_down.yml
  scale_out.yml
  scale_down.yml
  status.yml
  sql.yml
  backup.yml
  test.yml
  test_e2e.yml
)
for pb in "${expected_playbooks[@]}"; do
  assert_file_exists "${PROJECT_ROOT}/ansible/playbooks/${pb}"
done
pass_count=$((pass_count + 1))

echo "=== [2/5] Checking ansible-inventory resolution for local and vps ==="
for inv in "${inventories[@]}"; do
  inv_json="$(ansible-inventory -i "${inv}" --list)"
  if ! printf '%s\n' "${inv_json}" | jq -e '.clickhouse_hosts.hosts | length >= 1' >/dev/null; then
    echo "FAIL: Inventory ${inv} did not resolve group 'clickhouse_hosts' with >= 1 host." >&2
    exit 1
  fi
  echo "OK: ansible-inventory ${inv#${PROJECT_ROOT}/}"
  pass_count=$((pass_count + 1))
done

echo "=== [3/5] Running ansible-playbook --syntax-check for all playbooks x inventories ==="
for playbook in "${PROJECT_ROOT}"/ansible/playbooks/*.yml; do
  for inv in "${inventories[@]}"; do
    ansible-playbook -i "${inv}" --syntax-check "${playbook}" >/dev/null
    echo "OK: syntax-check ${playbook#${PROJECT_ROOT}/} (${inv#${PROJECT_ROOT}/})"
    pass_count=$((pass_count + 1))
  done
done

echo "=== [4/5] Checking zero external Ansible collection dependencies ==="
if grep -rnE '(community\.docker|ansible\.posix)\.' "${PROJECT_ROOT}/ansible" >/dev/null 2>&1; then
  echo "FAIL: Found external collection reference under ansible/ (must use ansible.builtin only):" >&2
  grep -rnE '(community\.docker|ansible\.posix)\.' "${PROJECT_ROOT}/ansible" >&2
  exit 1
fi
echo "OK: Zero external collection references in ansible/"
pass_count=$((pass_count + 1))

echo "=== [5/5] Checking shell (bash -n) and Python (py_compile) syntax ==="
while IFS= read -r -d '' sh_file; do
  bash -n "${sh_file}"
  pass_count=$((pass_count + 1))
done < <(find "${PROJECT_ROOT}/scripts" "${PROJECT_ROOT}/tests" -type f -name '*.sh' -print0 | sort -z)
echo "OK: bash -n passed for all scripts/*.sh and tests/*.sh"

while IFS= read -r -d '' py_file; do
  python3 -B -m py_compile "${py_file}"
  pass_count=$((pass_count + 1))
done < <(find "${PROJECT_ROOT}/scripts" "${PROJECT_ROOT}/tests" -type f -name '*.py' -print0 | sort -z)
echo "OK: py_compile passed for all scripts/**/*.py and tests/*.py"

echo "PASS: test_ansible_syntax.sh (${pass_count} checks passed)"
