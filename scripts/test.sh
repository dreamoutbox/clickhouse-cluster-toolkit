#!/usr/bin/env bash
# Runs an end-to-end CRUD and cross-node replication test against the running ClickHouse cluster
# via the Ansible test playbook. Cleans up automatically unless --keep is specified.
#
# Usage:
#   ./scripts/test.sh [--keep] [--db <database_name>]
#
# Examples:
#   ./scripts/test.sh
#   ./scripts/test.sh --keep
#   ./scripts/test.sh --db my_crud_check

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./shared/capture_env_overrides.sh
source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
# shellcheck source=./shared/load_env.sh
source "${PROJECT_ROOT}/scripts/shared/load_env.sh"
# shellcheck source=./shared/validate_sql_identifier.sh
source "${PROJECT_ROOT}/scripts/shared/validate_sql_identifier.sh"
# shellcheck source=./shared/run_playbook.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook.sh"

capture_env_overrides
load_env "${PROJECT_ROOT}"

readonly DEFAULT_TEST_DB="ch_cluster_crud_test"

test_db="${DEFAULT_TEST_DB}"
keep_schema="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep)
      keep_schema="true"
      shift
      ;;
    --db)
      if [[ $# -lt 2 ]]; then
        echo "Error: --db requires a value." >&2
        exit 1
      fi
      test_db="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--keep] [--db <database_name>]"
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'. Usage: $0 [--keep] [--db <database_name>]" >&2
      exit 1
      ;;
  esac
done

validate_sql_identifier "${test_db}" "--db"

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(
  --output "${vars_file}"
  --var "test_db=${test_db}"
  --bool-var "test_keep=${keep_schema}"
)
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook "${PROJECT_ROOT}" "ansible/playbooks/test.yml" -e "@${vars_file}"
