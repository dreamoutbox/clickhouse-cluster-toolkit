#!/usr/bin/env bash
# Offline runtime playbook regression tests using a lightweight fake docker CLI in PATH.
# Executes ansible/playbooks/test.yml, ansible/playbooks/test_e2e.yml,
# clickhouse_common/tasks/load_target_env.yml (inline # comments), and
# ansible/playbooks/status.yml (delegate_to: localhost under vps inventory + read-only HOME).
#
# Usage:
#   ./tests/test_playbooks_runtime.sh
#
# Example:
#   ./tests/test_playbooks_runtime.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/clickhouse-runtime-test-XXXXXX")"
cleanup() {
  rm -rf "${TEST_TMP}"
}
trap cleanup EXIT

FAKE_BIN="${TEST_TMP}/bin"
TMP_ANSIBLE_DIR="${TEST_TMP}/ansible_home"
TEST_PROJECT="${TEST_TMP}/project"
STATE_FILE="${TEST_TMP}/fake_ch_state"
DB_DROPPED_FILE="${TEST_TMP}/fake_db_dropped"
DOCKER_CALLS_LOG="${TEST_TMP}/fake_docker_calls.log"

mkdir -p "${FAKE_BIN}" "${TMP_ANSIBLE_DIR}/tmp" "${TEST_PROJECT}/config/server" \
  "${TEST_PROJECT}/generated" "${TEST_PROJECT}/scripts/subs/backup"
chmod 0700 "${TMP_ANSIBLE_DIR}" "${TMP_ANSIBLE_DIR}/tmp"

cp "${PROJECT_ROOT}/config/server/common.xml" "${TEST_PROJECT}/config/server/common.xml"
cp "${PROJECT_ROOT}/docker-compose.yml" "${TEST_PROJECT}/docker-compose.yml"
printf '3\n' > "${TEST_PROJECT}/generated/.node-count"

cat <<'EOF' > "${TEST_PROJECT}/scripts/subs/backup/s3_ensure_bucket.py"
#!/usr/bin/env python3
print("exists")
EOF
chmod +x "${TEST_PROJECT}/scripts/subs/backup/s3_ensure_bucket.py"

cat <<'EOF' > "${TEST_PROJECT}/scripts/subs/backup/s3_list_backups.py"
#!/usr/bin/env python3
import os
name = os.environ.get("FAKE_BACKUP_NAME", "rt-e2e-snap")
print("NAME         FILES        SIZE  LAST_MODIFIED")
print(f"{name}           3     1.0 KiB  2026-12-28T13:00:00.000Z")
EOF
chmod +x "${TEST_PROJECT}/scripts/subs/backup/s3_list_backups.py"

cat <<'EOF' > "${FAKE_BIN}/docker"
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "${DOCKER_CALLS_LOG}"

if [[ "${1:-}" == "volume" ]]; then
  exit 0
fi

if [[ "${1:-}" == "compose" ]]; then
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --project-directory|-p)
        shift 2
        ;;
      -f)
        if [[ -z "${2:-}" || ! -f "${2:-}" ]]; then
          echo "compose file \"${2:-}\" is invalid: open ${2:-}: no such file or directory" >&2
          exit 1
        fi
        shift 2
        ;;
      version)
        echo "Docker Compose version v2.29.0"
        exit 0
        ;;
      ps)
        if [[ " $* " == *" --services "* ]]; then
          echo "clickhouse-node-1"
        else
          echo "clickhouse-node-1 running"
        fi
        exit 0
        ;;
      up|down)
        exit 0
        ;;
      exec)
        shift
        # Extract --query <sql> argument.
        query=""
        while [[ $# -gt 0 ]]; do
          if [[ "$1" == "--query" ]]; then
            query="${2:-}"
            break
          fi
          shift
        done

        if [[ "${query}" == *"SELECT count() FROM system.clusters"* ]]; then
          if [[ -f "${FAKE_PROJECT_DIR}/generated/.node-count" ]]; then
            tr -d '[:space:]' < "${FAKE_PROJECT_DIR}/generated/.node-count"
            echo ""
          else
            echo "3"
          fi
          exit 0
        fi

        if [[ "${query}" == *"SELECT count() FROM system.databases"* ]]; then
          if [[ -f "${DB_DROPPED_FILE}" ]]; then
            echo "0"
          else
            echo "1"
          fi
          exit 0
        fi

        if [[ "${query}" == *"CREATE TABLE "* ]]; then
          if [[ "${query}" == *"IF NOT EXISTS"* ]]; then
            exit 0
          fi
          printf 'created\n' > "${STATE_FILE}"
          rm -f "${DB_DROPPED_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"ALTER TABLE "*" UPDATE "* ]]; then
          printf 'updated\n' > "${STATE_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"ALTER TABLE "*" DELETE "* ]]; then
          printf 'deleted\n' > "${STATE_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"VALUES (3, 'gamma', 30)"* ]]; then
          printf 'scaled_up\n' > "${STATE_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"VALUES (4, 'delta', 40)"* ]]; then
          printf 'scaled_down\n' > "${STATE_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"DROP DATABASE IF EXISTS"* ]]; then
          touch "${DB_DROPPED_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"RESTORE "* ]]; then
          rm -f "${DB_DROPPED_FILE}"
          exit 0
        fi

        if [[ "${query}" == *"SELECT id, name, quantity FROM"* ]]; then
          state="$(cat "${STATE_FILE}" 2>/dev/null || echo "created")"
          case "${state}" in
            created)
              printf '1\talpha\t10\n2\tbeta\t20\n'
              ;;
            updated)
              printf '1\talpha-updated\t99\n2\tbeta\t20\n'
              ;;
            deleted)
              printf '1\talpha-updated\t99\n'
              ;;
            scaled_up)
              printf '1\talpha-updated\t99\n3\tgamma\t30\n'
              ;;
            scaled_down)
              printf '1\talpha-updated\t99\n3\tgamma\t30\n4\tdelta\t40\n'
              ;;
          esac
          exit 0
        fi

        if [[ "${query}" == *"FROM system.clusters"* ]]; then
          echo "ch_cluster  1  1  clickhouse-node-1  9000  1"
          exit 0
        fi

        if [[ "${query}" == *"FROM system.zookeeper"* ]]; then
          echo "clickhouse  /"
          exit 0
        fi

        exit 0
        ;;
      *)
        shift
        ;;
    esac
  done
fi

exit 0
EOF
chmod +x "${FAKE_BIN}/docker"

export PATH="${FAKE_BIN}:${PATH}"
export ANSIBLE_CONFIG="${PROJECT_ROOT}/ansible.cfg"
export ANSIBLE_HOME="${TMP_ANSIBLE_DIR}"
export ANSIBLE_LOCAL_TEMP="${TMP_ANSIBLE_DIR}/tmp"
export FAKE_PROJECT_DIR="${TEST_PROJECT}"
export STATE_FILE DB_DROPPED_FILE DOCKER_CALLS_LOG
export FAKE_BACKUP_NAME="rt-e2e-snap"

pass_count=0

echo "=== [1/6] Running ansible/playbooks/test.yml end-to-end with fake docker ==="
rm -f "${STATE_FILE}" "${DB_DROPPED_FILE}" "${DOCKER_CALLS_LOG}"
ansible-playbook -i "${PROJECT_ROOT}/ansible/inventory/local/hosts.yml" \
  "${PROJECT_ROOT}/ansible/playbooks/test.yml" \
  -e "clickhouse_project_dir=${TEST_PROJECT}" \
  -e "test_db=rt_crud_db" >/dev/null

if [[ ! -f "${DB_DROPPED_FILE}" ]]; then
  echo "FAIL [test.yml]: expected cleanup DROP DATABASE to run" >&2
  exit 1
fi
pass_count=$((pass_count + 1))
echo "OK: test.yml runtime execution passed"

echo "=== [2/6] Running ansible/playbooks/test_e2e.yml end-to-end with fake docker ==="
rm -f "${STATE_FILE}" "${DB_DROPPED_FILE}" "${DOCKER_CALLS_LOG}"
printf '3\n' > "${TEST_PROJECT}/generated/.node-count"
ansible-playbook -i "${PROJECT_ROOT}/ansible/inventory/local/hosts.yml" \
  "${PROJECT_ROOT}/ansible/playbooks/test_e2e.yml" \
  -e "clickhouse_project_dir=${TEST_PROJECT}" \
  -e "test_db=rt_e2e_db" \
  -e "backup_name=rt-e2e-snap" \
  -e "scale_by=1" >/dev/null

if [[ "$(tr -d '[:space:]' < "${TEST_PROJECT}/generated/.node-count")" != "3" ]]; then
  echo "FAIL [test_e2e.yml]: expected final .node-count restored to 3" >&2
  exit 1
fi
if [[ ! -f "${DB_DROPPED_FILE}" ]]; then
  echo "FAIL [test_e2e.yml]: expected cleanup DROP DATABASE to run" >&2
  exit 1
fi
pass_count=$((pass_count + 1))
echo "OK: test_e2e.yml runtime execution passed"

echo "=== [3/6] Testing ansible/playbooks/sql.yml resolve mode with strict -f validation ==="
SQL_RESOLVE_OUT="${TEST_TMP}/sql_resolve.json"
ansible-playbook -i "${PROJECT_ROOT}/ansible/inventory/local/hosts.yml" \
  "${PROJECT_ROOT}/ansible/playbooks/sql.yml" \
  -e "clickhouse_project_dir=${TEST_PROJECT}" \
  -e "clickhouse_sql_mode=resolve" \
  -e "result_output_file=${SQL_RESOLVE_OUT}" >/dev/null

python3 -B - "${SQL_RESOLVE_OUT}" "${TEST_PROJECT}" <<'PY'
import json
import sys

desc_path, expected_project_dir = sys.argv[1], sys.argv[2]
with open(desc_path, "r", encoding="utf-8") as fh:
    desc = json.load(fh)
if desc.get("project_dir") != expected_project_dir:
    raise SystemExit(
        f"FAIL [sql.yml resolve]: expected project_dir={expected_project_dir!r}, got {desc.get('project_dir')!r}"
    )
if desc.get("has_nodes_compose") is not True:
    raise SystemExit(
        f"FAIL [sql.yml resolve]: expected has_nodes_compose=True, got {desc.get('has_nodes_compose')!r}"
    )
PY
pass_count=$((pass_count + 1))
echo "OK: sql.yml resolve mode passed"

echo "=== [4/6] Testing ansible/playbooks/compose_down.yml with strict -f validation ==="
ansible-playbook -i "${PROJECT_ROOT}/ansible/inventory/local/hosts.yml" \
  "${PROJECT_ROOT}/ansible/playbooks/compose_down.yml" \
  -e "clickhouse_project_dir=${TEST_PROJECT}" \
  -e "remove_volumes=false" \
  -e "reset_generated=false" >/dev/null
pass_count=$((pass_count + 1))
echo "OK: compose_down.yml runtime execution passed"

echo "=== [5/6] Testing load_target_env.yml inline # comments ==="
ENV_TEST_PROJECT="${TEST_TMP}/env_project"
mkdir -p "${ENV_TEST_PROJECT}"
cat <<'EOF' > "${ENV_TEST_PROJECT}/.env"
DEFAULT_NODE_COUNT=4 # inline comment after unquoted integer
CLUSTER_NAME="my_cluster" # inline comment after double-quoted value
CLICKHOUSE_DB='quoted_db' # inline comment after single-quoted value
CLICKHOUSE_USER=ops_user # another # comment
EOF

ENV_PB="${TEST_TMP}/check_env_comments.yml"
cat <<'EOF' > "${ENV_PB}"
---
- name: Verify load_target_env strips inline comments
  hosts: clickhouse_hosts
  gather_facts: false
  tasks:
    - name: Load target env
      ansible.builtin.include_role:
        name: clickhouse_common
        tasks_from: load_target_env.yml

    - name: Assert parsed values strip inline comments
      ansible.builtin.assert:
        that:
          - (eff_default_node_count | int) == 4
          - eff_cluster_name == 'my_cluster'
          - eff_clickhouse_db == 'quoted_db'
          - eff_clickhouse_user == 'ops_user'
        fail_msg: >-
          Unexpected parsed values:
          default_node_count={{ eff_default_node_count }},
          cluster={{ eff_cluster_name }},
          db={{ eff_clickhouse_db }},
          user={{ eff_clickhouse_user }}
EOF

ansible-playbook -i "${PROJECT_ROOT}/ansible/inventory/local/hosts.yml" \
  "${ENV_PB}" \
  -e "clickhouse_project_dir=${ENV_TEST_PROJECT}" >/dev/null
pass_count=$((pass_count + 1))
echo "OK: load_target_env.yml inline comment parsing passed"

echo "=== [6/6] Testing delegate_to: localhost under vps inventory + read-only HOME ==="
VPS_INV_COPY="${TEST_TMP}/vps_inv"
VPS_STATUS_OUT="${TEST_TMP}/vps_status.txt"
cp -R "${PROJECT_ROOT}/ansible/inventory/vps" "${VPS_INV_COPY}"
mkdir -p "${VPS_INV_COPY}/host_vars" "${TEST_TMP}/vps_rtmp"
cat <<EOF > "${VPS_INV_COPY}/host_vars/clickhouse-vps.yml"
ansible_connection: local
ansible_python_interpreter: "{{ ansible_playbook_python }}"
ansible_remote_tmp: "${TEST_TMP}/vps_rtmp"
EOF

(
  export HOME="/nonexistent-ro-home"
  unset ANSIBLE_HOME ANSIBLE_LOCAL_TEMP ANSIBLE_CONFIG ANSIBLE_SSH_CONTROL_PATH_DIR
  # shellcheck source=../scripts/shared/prepare_ansible_env.sh
  source "${PROJECT_ROOT}/scripts/shared/prepare_ansible_env.sh"
  prepare_ansible_env "${PROJECT_ROOT}"
  ansible-playbook \
    -i "${VPS_INV_COPY}/hosts.yml" \
    "${PROJECT_ROOT}/ansible/playbooks/status.yml" \
    -e "clickhouse_project_dir=${TEST_PROJECT}" \
    -e "result_output_file=${VPS_STATUS_OUT}" >/dev/null
)

if [[ ! -f "${VPS_STATUS_OUT}" ]] || ! grep -Fq "Cluster: ch_cluster | Configured replicas: 3" "${VPS_STATUS_OUT}"; then
  echo "FAIL [delegate_to localhost]: expected status output at ${VPS_STATUS_OUT}" >&2
  exit 1
fi
pass_count=$((pass_count + 1))
echo "OK: delegate_to: localhost under vps inventory + read-only HOME passed"

echo "PASS: test_playbooks_runtime.sh (${pass_count} checks passed)"
