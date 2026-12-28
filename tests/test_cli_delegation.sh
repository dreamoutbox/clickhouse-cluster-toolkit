#!/usr/bin/env bash
# Black-box CLI parsing, validation, and Ansible delegation tests for all scripts/*.sh wrappers.
# Prepends mock ansible-playbook, docker, and ssh binaries to PATH to verify argument validation,
# playbook selection, key-specific JSON extra-vars forwarding, S3 CLI overrides, target inventory
# switching, caller env precedence, read-only HOME fallback, stdin preservation and remote SSH
# descriptor handling in sql.sh, and non-zero exit code propagation.
#
# Usage:
#   ./tests/test_cli_delegation.sh
#
# Example:
#   ./tests/test_cli_delegation.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/clickhouse-cli-test-XXXXXX")"
cleanup() {
  rm -rf "${TEST_TMP}"
}
trap cleanup EXIT

MOCK_BIN="${TEST_TMP}/bin"
MOCK_CALLS_DIR="${TEST_TMP}/calls"
MOCK_LOG="${TEST_TMP}/ansible_calls.log"
DOCKER_LOG="${TEST_TMP}/docker_calls.log"
DOCKER_STDIN="${TEST_TMP}/docker_stdin.txt"
SSH_LOG="${TEST_TMP}/ssh_calls.log"
SSH_STDIN="${TEST_TMP}/ssh_stdin.txt"
CUSTOM_INV="${TEST_TMP}/custom_hosts.yml"

mkdir -p "${MOCK_BIN}" "${MOCK_CALLS_DIR}"
cat <<'EOF' > "${CUSTOM_INV}"
all:
  children:
    clickhouse_hosts:
      hosts:
        custom-node:
          ansible_connection: local
EOF

cat <<'EOF' > "${MOCK_BIN}/ansible-playbook"
#!/usr/bin/env bash
set -euo pipefail

call_num=1
if [[ -f "${MOCK_CALLS_DIR}/count" ]]; then
  call_num=$(( $(cat "${MOCK_CALLS_DIR}/count") + 1 ))
fi
printf '%s\n' "${call_num}" > "${MOCK_CALLS_DIR}/count"

if [[ "${MOCK_DRAIN_STDIN:-0}" == "1" ]]; then
  drained_stdin="$(cat || true)"
  printf '%s' "${drained_stdin}" > "${MOCK_CALLS_DIR}/call_${call_num}.stdin"
fi

inventory=""
playbook=""
result_output_file=""
vars_json="{}"

args=("$@")
idx=0
while (( idx < ${#args[@]} )); do
  arg="${args[$idx]}"
  case "${arg}" in
    -i|--inventory)
      idx=$((idx + 1))
      inventory="${args[$idx]:-}"
      ;;
    -e|--extra-vars)
      idx=$((idx + 1))
      ev="${args[$idx]:-}"
      if [[ "${ev}" == @* ]]; then
        ev_file="${ev#@}"
        if [[ -f "${ev_file}" ]]; then
          cp "${ev_file}" "${MOCK_CALLS_DIR}/call_${call_num}.json"
          vars_json="$(cat "${ev_file}")"
          extracted="$(jq -r '.result_output_file // empty' "${ev_file}" 2>/dev/null || true)"
          if [[ -n "${extracted}" ]]; then
            result_output_file="${extracted}"
          fi
        fi
      elif [[ "${ev}" == result_output_file=* ]]; then
        result_output_file="${ev#result_output_file=}"
      fi
      ;;
    -*)
      ;;
    *)
      playbook="${arg}"
      ;;
  esac
  idx=$((idx + 1))
done

if [[ ! -f "${MOCK_CALLS_DIR}/call_${call_num}.json" ]]; then
  printf '%s\n' "${vars_json}" > "${MOCK_CALLS_DIR}/call_${call_num}.json"
fi

printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
  "${call_num}" \
  "${playbook}" \
  "${inventory}" \
  "${ANSIBLE_CONFIG:-}" \
  "${ANSIBLE_HOME:-}" \
  "${ANSIBLE_LOCAL_TEMP:-}" >> "${MOCK_LOG}"

if [[ "${MOCK_ANSIBLE_EXIT_CODE:-0}" != "0" ]]; then
  echo "mock ansible failure (exit ${MOCK_ANSIBLE_EXIT_CODE})" >&2
  exit "${MOCK_ANSIBLE_EXIT_CODE}"
fi

if [[ -n "${result_output_file}" ]]; then
  mkdir -p "$(dirname "${result_output_file}")"
  if [[ -n "${MOCK_SQL_DESCRIPTOR_FILE:-}" && -f "${MOCK_SQL_DESCRIPTOR_FILE}" ]]; then
    cp "${MOCK_SQL_DESCRIPTOR_FILE}" "${result_output_file}"
  elif [[ -n "${MOCK_RESULT_FILE:-}" && -f "${MOCK_RESULT_FILE}" ]]; then
    cp "${MOCK_RESULT_FILE}" "${result_output_file}"
  else
    printf '%s\n' "mock-ansible-output" > "${result_output_file}"
  fi
fi

echo "ANSIBLE MOCK OK"
EOF
chmod +x "${MOCK_BIN}/ansible-playbook"

cat <<'EOF' > "${MOCK_BIN}/docker"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${DOCKER_LOG}"
cat > "${DOCKER_STDIN}" || true
EOF
chmod +x "${MOCK_BIN}/docker"

cat <<'EOF' > "${MOCK_BIN}/ssh"
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${SSH_LOG}"
cat > "${SSH_STDIN}" || true
EOF
chmod +x "${MOCK_BIN}/ssh"

export PATH="${MOCK_BIN}:${PATH}"
export MOCK_CALLS_DIR MOCK_LOG DOCKER_LOG DOCKER_STDIN SSH_LOG SSH_STDIN

pass_count=0

reset_logs() {
  rm -f "${MOCK_LOG}" "${DOCKER_LOG}" "${DOCKER_STDIN}" "${SSH_LOG}" "${SSH_STDIN}" \
    "${MOCK_CALLS_DIR}/count" "${MOCK_CALLS_DIR}"/call_*
}

call_count() {
  if [[ -f "${MOCK_CALLS_DIR}/count" ]]; then
    cat "${MOCK_CALLS_DIR}/count"
  else
    echo "0"
  fi
}

last_call_line() {
  tail -n 1 "${MOCK_LOG}"
}

last_call_json() {
  local n
  n="$(call_count)"
  cat "${MOCK_CALLS_DIR}/call_${n}.json"
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL [${label}]: expected '${expected}', got '${actual}'" >&2
    exit 1
  fi
}

assert_expect_fail() {
  local expected_code="$1"
  local label="$2"
  shift 2
  set +e
  "$@" >/dev/null 2>"${TEST_TMP}/err.log"
  local rc=$?
  set -e
  if [[ "${expected_code}" == "nonzero" ]]; then
    if (( rc == 0 )); then
      echo "FAIL [${label}]: expected non-zero exit code, got 0" >&2
      exit 1
    fi
  elif (( rc != expected_code )); then
    echo "FAIL [${label}]: expected exit ${expected_code}, got ${rc}. stderr: $(cat "${TEST_TMP}/err.log")" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
}

assert_json_field() {
  local json_text="$1"
  local jq_expr="$2"
  local expected="$3"
  local label="$4"
  local actual
  actual="$(printf '%s\n' "${json_text}" | jq -r "${jq_expr}")"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "FAIL [${label}]: expected ${jq_expr} == '${expected}', got '${actual}'. JSON: ${json_text}" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
}

assert_delegated() {
  local expected_playbook="$1"
  local expected_inv_suffix="$2"
  local label="$3"
  shift 3

  reset_logs
  "$@" >"${TEST_TMP}/out.log" 2>"${TEST_TMP}/err.log"
  assert_eq "$(call_count)" "1" "${label} call count"

  local line pb inv
  line="$(last_call_line)"
  IFS=$'\t' read -r _ pb inv _ _ _ <<< "${line}"
  assert_eq "$(basename "${pb}")" "${expected_playbook}" "${label} playbook"
  if [[ "${inv}" != *"${expected_inv_suffix}" ]]; then
    echo "FAIL [${label}]: expected inventory ending with '${expected_inv_suffix}', got '${inv}'" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
}

echo "=== [1/5] Testing --help across all 9 operational scripts (must exit 0 without calling Ansible) ==="
all_scripts=(
  compose-up.sh
  compose-down.sh
  scale-out.sh
  scale-down.sh
  status.sh
  sql.sh
  backup.sh
  test.sh
  test-e2e.sh
)
for s in "${all_scripts[@]}"; do
  reset_logs
  "${PROJECT_ROOT}/scripts/${s}" --help >/dev/null
  assert_eq "$(call_count)" "0" "${s} --help no ansible call"
  pass_count=$((pass_count + 1))
done
echo "OK: --help checks passed"

echo "=== [2/5] Testing CLI argument validation errors (must exit 1 without calling Ansible) ==="
invalid_cases=(
  "compose-up_unknown|${PROJECT_ROOT}/scripts/compose-up.sh|--bogus"
  "compose-up_zero|${PROJECT_ROOT}/scripts/compose-up.sh|--nodes|0"
  "compose-up_alpha|${PROJECT_ROOT}/scripts/compose-up.sh|--nodes|abc"
  "compose-down_unknown|${PROJECT_ROOT}/scripts/compose-down.sh|--bogus"
  "scale-out_zero|${PROJECT_ROOT}/scripts/scale-out.sh|0"
  "scale-out_to_zero|${PROJECT_ROOT}/scripts/scale-out.sh|--to|0"
  "scale-out_to_extra|${PROJECT_ROOT}/scripts/scale-out.sh|--to|6|extra"
  "scale-out_add_extra|${PROJECT_ROOT}/scripts/scale-out.sh|2|extra"
  "scale-down_zero|${PROJECT_ROOT}/scripts/scale-down.sh|0"
  "scale-down_combine|${PROJECT_ROOT}/scripts/scale-down.sh|1|--to|2"
  "scale-down_extra|${PROJECT_ROOT}/scripts/scale-down.sh|1|2"
  "status_unknown|${PROJECT_ROOT}/scripts/status.sh|--bogus"
  "sql_node_zero|${PROJECT_ROOT}/scripts/sql.sh|-n|0"
  "sql_bad_db|${PROJECT_ROOT}/scripts/sql.sh|-d|bad-db"
  "sql_unknown|${PROJECT_ROOT}/scripts/sql.sh|--bogus"
  "backup_unknown_cmd|${PROJECT_ROOT}/scripts/backup.sh|bogus"
  "backup_load_no_name|${PROJECT_ROOT}/scripts/backup.sh|load"
  "backup_scope_conflict|${PROJECT_ROOT}/scripts/backup.sh|save|--all|--db|demo"
  "backup_bad_url_style|${PROJECT_ROOT}/scripts/backup.sh|save|--url-style|invalid"
  "backup_bad_endpoint|${PROJECT_ROOT}/scripts/backup.sh|save|--endpoint|ftp://bad"
  "backup_ext_no_bucket|${PROJECT_ROOT}/scripts/backup.sh|save|--endpoint|https://s3.example.com"
  "backup_ext_no_keys|${PROJECT_ROOT}/scripts/backup.sh|save|--endpoint|https://s3.example.com|--bucket|my-bkt"
  "backup_bad_name|${PROJECT_ROOT}/scripts/backup.sh|save|--name|bad name"
  "backup_drop_with_all|${PROJECT_ROOT}/scripts/backup.sh|load|snap1|--all|--drop-existing"
  "backup_as_db_no_db|${PROJECT_ROOT}/scripts/backup.sh|load|snap1|--as-db|other_db"
  "test_bad_db|${PROJECT_ROOT}/scripts/test.sh|--db|1bad"
  "test_unknown|${PROJECT_ROOT}/scripts/test.sh|--bogus"
  "test_e2e_zero_scale|${PROJECT_ROOT}/scripts/test-e2e.sh|--scale-by|0"
  "test_e2e_bad_db|${PROJECT_ROOT}/scripts/test-e2e.sh|--db|bad-db"
  "test_e2e_bad_backup|${PROJECT_ROOT}/scripts/test-e2e.sh|--backup-name|bad name"
)

for entry in "${invalid_cases[@]}"; do
  IFS='|' read -r label script_path arg1 arg2 arg3 arg4 arg5 arg6 <<< "${entry}"
  cmd=("${script_path}")
  for a in "${arg1:-}" "${arg2:-}" "${arg3:-}" "${arg4:-}" "${arg5:-}" "${arg6:-}"; do
    [[ -n "${a}" ]] && cmd+=("${a}")
  done
  reset_logs
  assert_expect_fail 1 "${label}" env -u S3_BUCKET -u S3_ACCESS_KEY -u S3_SECRET_KEY -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY "${cmd[@]}"
  assert_eq "$(call_count)" "0" "${label} no ansible call"
done

reset_logs
assert_expect_fail 1 "invalid_TARGET_ENV" env TARGET_ENV=staging "${PROJECT_ROOT}/scripts/status.sh"
assert_eq "$(call_count)" "0" "invalid_TARGET_ENV no ansible call"
echo "OK: CLI validation checks passed"

echo "=== [3/5] Testing playbook delegation & key-specific extra-vars forwarding ==="
assert_delegated "compose_up.yml" "ansible/inventory/local/hosts.yml" "compose-up default" \
  "${PROJECT_ROOT}/scripts/compose-up.sh"
assert_json_field "$(last_call_json)" '. | has("cli_node_count")' "false" "compose-up default omits cli_node_count"

assert_delegated "compose_up.yml" "ansible/inventory/local/hosts.yml" "compose-up --nodes 5" \
  "${PROJECT_ROOT}/scripts/compose-up.sh" --nodes 5
assert_json_field "$(last_call_json)" '.cli_node_count' "5" "compose-up --nodes 5"

assert_delegated "compose_down.yml" "ansible/inventory/local/hosts.yml" "compose-down default" \
  "${PROJECT_ROOT}/scripts/compose-down.sh"
json_cd_def="$(last_call_json)"
assert_json_field "${json_cd_def}" '.remove_volumes' "false" "compose-down default remove_volumes"
assert_json_field "${json_cd_def}" '.reset_generated' "false" "compose-down default reset_generated"

assert_delegated "compose_down.yml" "ansible/inventory/local/hosts.yml" "compose-down -v --reset" \
  "${PROJECT_ROOT}/scripts/compose-down.sh" -v --reset
json_cd="$(last_call_json)"
assert_json_field "${json_cd}" '.remove_volumes' "true" "compose-down -v remove_volumes"
assert_json_field "${json_cd}" '.reset_generated' "true" "compose-down --reset reset_generated"

assert_delegated "scale_out.yml" "ansible/inventory/local/hosts.yml" "scale-out default" \
  "${PROJECT_ROOT}/scripts/scale-out.sh"
assert_json_field "$(last_call_json)" '.cli_add_count' "1" "scale-out default cli_add_count"

assert_delegated "scale_out.yml" "ansible/inventory/local/hosts.yml" "scale-out --to 6" \
  "${PROJECT_ROOT}/scripts/scale-out.sh" --to 6
assert_json_field "$(last_call_json)" '.cli_target_node_count' "6" "scale-out --to 6"

assert_delegated "scale_down.yml" "ansible/inventory/local/hosts.yml" "scale-down 2 --purge-volumes" \
  "${PROJECT_ROOT}/scripts/scale-down.sh" 2 --purge-volumes
json_sd="$(last_call_json)"
assert_json_field "${json_sd}" '.cli_remove_count' "2" "scale-down cli_remove_count"
assert_json_field "${json_sd}" '.purge_volumes' "true" "scale-down --purge-volumes"

assert_delegated "scale_down.yml" "ansible/inventory/local/hosts.yml" "scale-down --to 2" \
  "${PROJECT_ROOT}/scripts/scale-down.sh" --to 2
json_sd_to="$(last_call_json)"
assert_json_field "${json_sd_to}" '.cli_target_node_count' "2" "scale-down --to 2"
assert_json_field "${json_sd_to}" '.purge_volumes' "false" "scale-down --to 2 purge_volumes"

MOCK_RESULT_FILE="${TEST_TMP}/status_mock.txt"
printf 'Cluster: ch_cluster | Configured replicas: 3\n' > "${MOCK_RESULT_FILE}"
export MOCK_RESULT_FILE
assert_delegated "status.yml" "ansible/inventory/local/hosts.yml" "status" \
  "${PROJECT_ROOT}/scripts/status.sh"
assert_eq "$(cat "${TEST_TMP}/out.log")" "Cluster: ch_cluster | Configured replicas: 3" "status captured stdout"

printf '42\n' > "${MOCK_RESULT_FILE}"
assert_delegated "sql.yml" "ansible/inventory/local/hosts.yml" "sql -q" \
  "${PROJECT_ROOT}/scripts/sql.sh" -n 2 -d demo -q "SELECT 1"
json_sql="$(last_call_json)"
assert_json_field "${json_sql}" '.clickhouse_sql_mode' "query" "sql mode query"
assert_json_field "${json_sql}" '.sql_node_index' "2" "sql -n 2"
assert_json_field "${json_sql}" '.sql_database' "demo" "sql -d demo"
assert_json_field "${json_sql}" '.sql_query' "SELECT 1" "sql -q"
assert_eq "$(cat "${TEST_TMP}/out.log")" "42" "sql -q captured stdout"
unset MOCK_RESULT_FILE

assert_delegated "backup.yml" "ansible/inventory/local/hosts.yml" "backup save" \
  "${PROJECT_ROOT}/scripts/backup.sh" save --name pre-mig --db demo
json_bsave="$(last_call_json)"
assert_json_field "${json_bsave}" '.backup_action' "save" "backup save action"
assert_json_field "${json_bsave}" '.backup_name' "pre-mig" "backup save name"
assert_json_field "${json_bsave}" '.backup_scope' "db" "backup save scope"
assert_json_field "${json_bsave}" '.backup_target' "demo" "backup save target"

assert_delegated "backup.yml" "ansible/inventory/local/hosts.yml" "backup save with S3 overrides" \
  "${PROJECT_ROOT}/scripts/backup.sh" save --name s3snap --db demo \
  --endpoint https://s3.example.com:8443 --bucket custom-bkt --prefix custom/pfx \
  --region ap-southeast-1 --access-key AKIA123 --secret-key SEC456 --url-style virtual
json_bs3="$(last_call_json)"
assert_json_field "${json_bs3}" '.cli_s3_endpoint' "https://s3.example.com:8443" "backup cli_s3_endpoint"
assert_json_field "${json_bs3}" '.cli_s3_bucket' "custom-bkt" "backup cli_s3_bucket"
assert_json_field "${json_bs3}" '.cli_s3_prefix' "custom/pfx" "backup cli_s3_prefix"
assert_json_field "${json_bs3}" '.cli_s3_region' "ap-southeast-1" "backup cli_s3_region"
assert_json_field "${json_bs3}" '.cli_s3_access_key' "AKIA123" "backup cli_s3_access_key"
assert_json_field "${json_bs3}" '.cli_s3_secret_key' "SEC456" "backup cli_s3_secret_key"
assert_json_field "${json_bs3}" '.cli_s3_url_style' "virtual" "backup cli_s3_url_style"

MOCK_RESULT_FILE="${TEST_TMP}/backup_list.txt"
printf 'NAME  FILES  SIZE  LAST_MODIFIED\npre-mig  3  1.0 KiB  2026-12-28T12:00:00Z\n' > "${MOCK_RESULT_FILE}"
export MOCK_RESULT_FILE
assert_delegated "backup.yml" "ansible/inventory/local/hosts.yml" "backup list" \
  "${PROJECT_ROOT}/scripts/backup.sh" list
assert_json_field "$(last_call_json)" '.backup_action' "list" "backup list action"
if ! grep -q "pre-mig" "${TEST_TMP}/out.log"; then
  echo "FAIL [backup list]: expected pre-mig in stdout" >&2
  exit 1
fi
unset MOCK_RESULT_FILE

assert_delegated "backup.yml" "ansible/inventory/local/hosts.yml" "backup load" \
  "${PROJECT_ROOT}/scripts/backup.sh" load pre-mig --db demo --as-db demo_v2 --drop-existing --allow-non-empty
json_bload="$(last_call_json)"
assert_json_field "${json_bload}" '.backup_action' "load" "backup load action"
assert_json_field "${json_bload}" '.backup_name' "pre-mig" "backup load name"
assert_json_field "${json_bload}" '.backup_scope' "db" "backup load scope"
assert_json_field "${json_bload}" '.backup_target' "demo" "backup load target"
assert_json_field "${json_bload}" '.backup_as_db' "demo_v2" "backup load as_db"
assert_json_field "${json_bload}" '.backup_drop_existing' "true" "backup load drop_existing"
assert_json_field "${json_bload}" '.backup_allow_non_empty' "true" "backup load allow_non_empty"

assert_delegated "test.yml" "ansible/inventory/local/hosts.yml" "test.sh" \
  "${PROJECT_ROOT}/scripts/test.sh" --keep --db my_crud_db
json_test="$(last_call_json)"
assert_json_field "${json_test}" '.test_db' "my_crud_db" "test.sh --db"
assert_json_field "${json_test}" '.test_keep' "true" "test.sh --keep"

assert_delegated "test_e2e.yml" "ansible/inventory/local/hosts.yml" "test-e2e.sh with S3 overrides" \
  "${PROJECT_ROOT}/scripts/test-e2e.sh" --scale-by 2 --db my_e2e_db --backup-name snap_e2e --keep \
  --endpoint https://s3.example.com --bucket e2e-bkt --prefix e2e/pfx \
  --region eu-west-1 --access-key AKIAE2E --secret-key SECE2E --url-style virtual
json_e2e="$(last_call_json)"
assert_json_field "${json_e2e}" '.scale_by' "2" "test-e2e --scale-by"
assert_json_field "${json_e2e}" '.test_db' "my_e2e_db" "test-e2e --db"
assert_json_field "${json_e2e}" '.backup_name' "snap_e2e" "test-e2e --backup-name"
assert_json_field "${json_e2e}" '.test_keep' "true" "test-e2e --keep"
assert_json_field "${json_e2e}" '.cli_s3_endpoint' "https://s3.example.com" "test-e2e cli_s3_endpoint"
assert_json_field "${json_e2e}" '.cli_s3_bucket' "e2e-bkt" "test-e2e cli_s3_bucket"
assert_json_field "${json_e2e}" '.cli_s3_prefix' "e2e/pfx" "test-e2e cli_s3_prefix"
assert_json_field "${json_e2e}" '.cli_s3_region' "eu-west-1" "test-e2e cli_s3_region"
assert_json_field "${json_e2e}" '.cli_s3_access_key' "AKIAE2E" "test-e2e cli_s3_access_key"
assert_json_field "${json_e2e}" '.cli_s3_secret_key' "SECE2E" "test-e2e cli_s3_secret_key"
assert_json_field "${json_e2e}" '.cli_s3_url_style' "virtual" "test-e2e cli_s3_url_style"
echo "OK: Delegation & key-specific argument forwarding checks passed"

echo "=== [4/5] Testing sql.sh resolve mode (local stdin preservation, remote SSH descriptor, failure exit code) ==="
# 4a. Local piped stdin preservation.
MOCK_SQL_DESCRIPTOR_FILE="${TEST_TMP}/sql_desc_local.json"
cat <<EOF > "${MOCK_SQL_DESCRIPTOR_FILE}"
{
  "is_remote": false,
  "ansible_host": "localhost",
  "ansible_port": "22",
  "ansible_user": "",
  "ansible_ssh_private_key_file": "",
  "ansible_ssh_common_args": "",
  "project_dir": "${PROJECT_ROOT}",
  "compose_project_name": "clickhouse-cluster",
  "clickhouse_user": "default",
  "clickhouse_password": "",
  "clickhouse_db": "default",
  "has_nodes_compose": true,
  "docker_become": false
}
EOF
export MOCK_SQL_DESCRIPTOR_FILE
export MOCK_DRAIN_STDIN=1
reset_logs
printf 'SELECT 99;\n' | "${PROJECT_ROOT}/scripts/sql.sh" -n 1 -d default >"${TEST_TMP}/out.log" 2>"${TEST_TMP}/err.log"
assert_eq "$(call_count)" "1" "sql local piped resolve call count"
assert_json_field "$(last_call_json)" '.clickhouse_sql_mode' "resolve" "sql local resolve mode"
assert_eq "$(cat "${MOCK_CALLS_DIR}/call_1.stdin")" "" "sql.sh gave ansible-playbook empty stdin (< /dev/null)"
assert_eq "$(cat "${DOCKER_STDIN}")" "SELECT 99;" "sql.sh preserved piped stdin to docker compose exec"
if ! grep -q "exec -T clickhouse-node-1 clickhouse-client" "${DOCKER_LOG}"; then
  echo "FAIL [sql local piped]: expected docker compose exec -T clickhouse-node-1 clickhouse-client, got: $(cat "${DOCKER_LOG}")" >&2
  exit 1
fi
if ! grep -qF -- "-f ${PROJECT_ROOT}/docker-compose.yml" "${DOCKER_LOG}"; then
  echo "FAIL [sql local piped]: expected -f ${PROJECT_ROOT}/docker-compose.yml, got: $(cat "${DOCKER_LOG}")" >&2
  exit 1
fi
if ! grep -qF -- "-f ${PROJECT_ROOT}/generated/docker-compose.nodes.yml" "${DOCKER_LOG}"; then
  echo "FAIL [sql local piped]: expected -f ${PROJECT_ROOT}/generated/docker-compose.nodes.yml, got: $(cat "${DOCKER_LOG}")" >&2
  exit 1
fi
pass_count=$((pass_count + 1))
unset MOCK_SQL_DESCRIPTOR_FILE MOCK_DRAIN_STDIN

# 4b. Remote SSH resolve mode: is_remote=true, docker_become=true, clickhouse_db from descriptor, -- <extra args>.
MOCK_SQL_DESCRIPTOR_FILE="${TEST_TMP}/sql_desc_remote.json"
cat <<'EOF' > "${MOCK_SQL_DESCRIPTOR_FILE}"
{
  "is_remote": true,
  "ansible_host": "203.0.113.55",
  "ansible_port": "2222",
  "ansible_user": "deploy",
  "ansible_ssh_private_key_file": "/tmp/mock_id_ed25519",
  "ansible_ssh_common_args": "-o StrictHostKeyChecking=no",
  "project_dir": "/opt/ch",
  "compose_project_name": "prod_ch",
  "clickhouse_user": "admin",
  "clickhouse_password": "secret",
  "clickhouse_db": "analytics",
  "has_nodes_compose": true,
  "docker_become": true
}
EOF
export MOCK_SQL_DESCRIPTOR_FILE
reset_logs
printf 'SELECT 7;\n' | TARGET_ENV=vps "${PROJECT_ROOT}/scripts/sql.sh" -n 2 -- --format TabSeparated >"${TEST_TMP}/out.log" 2>"${TEST_TMP}/err.log"
assert_eq "$(call_count)" "1" "sql remote piped resolve call count"
assert_eq "$(cat "${SSH_STDIN}")" "SELECT 7;" "sql remote preserved piped stdin to ssh"
ssh_cmd_line="$(cat "${SSH_LOG}")"
for expected_part in \
  "-p 2222" \
  "-i /tmp/mock_id_ed25519" \
  "-o StrictHostKeyChecking=no" \
  "deploy@203.0.113.55" \
  "sudo docker compose --project-directory /opt/ch -p prod_ch -f /opt/ch/docker-compose.yml -f /opt/ch/generated/docker-compose.nodes.yml exec -T clickhouse-node-2 clickhouse-client --user admin --database analytics --multiline --password secret --format TabSeparated"; do
  if [[ "${ssh_cmd_line}" != *"${expected_part}"* ]]; then
    echo "FAIL [sql remote SSH]: expected '${expected_part}' in ssh command: ${ssh_cmd_line}" >&2
    exit 1
  fi
  pass_count=$((pass_count + 1))
done
unset MOCK_SQL_DESCRIPTOR_FILE

# 4c. Non-zero exit code propagation in sql.sh resolve mode (piped stdin).
reset_logs
set +e
printf 'SELECT 1;\n' | env MOCK_ANSIBLE_EXIT_CODE=5 "${PROJECT_ROOT}/scripts/sql.sh" -n 1 -d default >/dev/null 2>"${TEST_TMP}/err.log"
sql_resolve_rc=$?
set -e
assert_eq "${sql_resolve_rc}" "5" "sql resolve non-zero exit propagation"
if [[ -f "${DOCKER_LOG}" ]]; then
  echo "FAIL [sql resolve exit]: docker must not be invoked when ansible-playbook fails" >&2
  exit 1
fi
pass_count=$((pass_count + 1))
echo "OK: sql.sh resolve mode checks passed"

echo "=== [5/5] Testing target inventory switching, env precedence, read-only HOME, and exit codes ==="
assert_delegated "status.yml" "ansible/inventory/vps/hosts.yml" "TARGET_ENV=vps" \
  env TARGET_ENV=vps "${PROJECT_ROOT}/scripts/status.sh"

assert_delegated "status.yml" "${CUSTOM_INV}" "ANSIBLE_INVENTORY override" \
  env TARGET_ENV=vps ANSIBLE_INVENTORY="${CUSTOM_INV}" "${PROJECT_ROOT}/scripts/status.sh"

assert_delegated "status.yml" "ansible/inventory/vps/hosts.yml" "caller env explicit overrides" \
  env TARGET_ENV=vps CLUSTER_NAME=vps_custom_cluster CLICKHOUSE_PASSWORD="" "${PROJECT_ROOT}/scripts/status.sh"
json_env="$(last_call_json)"
assert_json_field "${json_env}" '.caller_env.CLUSTER_NAME' "vps_custom_cluster" "caller CLUSTER_NAME forwarded"
assert_json_field "${json_env}" '.caller_env.CLICKHOUSE_PASSWORD' "" "caller empty CLICKHOUSE_PASSWORD forwarded"

reset_logs
env -u CLUSTER_NAME TARGET_ENV=vps "${PROJECT_ROOT}/scripts/status.sh" >/dev/null
json_no_leak="$(last_call_json)"
assert_json_field "${json_no_leak}" '.caller_env | has("CLUSTER_NAME")' "false" "no local .env CLUSTER_NAME leak to vps"

# Read-only HOME fallback: ANSIBLE_HOME / ANSIBLE_LOCAL_TEMP must be set away from HOME.
reset_logs
env -u ANSIBLE_HOME -u ANSIBLE_LOCAL_TEMP -u ANSIBLE_CONFIG HOME="/nonexistent-ro-home" \
  "${PROJECT_ROOT}/scripts/status.sh" >/dev/null
ro_line="$(last_call_line)"
IFS=$'\t' read -r _ _ _ ro_cfg ro_ahome ro_atmp <<< "${ro_line}"
if [[ "${ro_cfg}" != "${PROJECT_ROOT}/ansible.cfg" ]]; then
  echo "FAIL [ro_home]: expected ANSIBLE_CONFIG='${PROJECT_ROOT}/ansible.cfg', got '${ro_cfg}'" >&2
  exit 1
fi
if [[ -z "${ro_ahome}" || "${ro_ahome}" == /nonexistent-ro-home* ]]; then
  echo "FAIL [ro_home]: ANSIBLE_HOME not redirected to writable temp dir: '${ro_ahome}'" >&2
  exit 1
fi
if [[ -z "${ro_atmp}" || "${ro_atmp}" == /nonexistent-ro-home* ]]; then
  echo "FAIL [ro_home]: ANSIBLE_LOCAL_TEMP not redirected to writable temp dir: '${ro_atmp}'" >&2
  exit 1
fi
pass_count=$((pass_count + 1))

# Non-zero exit code propagation.
reset_logs
assert_expect_fail 3 "exit_code_propagation_stream" env MOCK_ANSIBLE_EXIT_CODE=3 "${PROJECT_ROOT}/scripts/compose-up.sh"
assert_expect_fail 4 "exit_code_propagation_captured" env MOCK_ANSIBLE_EXIT_CODE=4 "${PROJECT_ROOT}/scripts/status.sh"

echo "PASS: test_cli_delegation.sh (${pass_count} checks passed)"
