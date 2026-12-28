#!/usr/bin/env bash
# Runs the full 6-stage end-to-end ClickHouse cluster verification pipeline via Ansible:
#   1. CRUD + replication test across all initial nodes
#   2. Scale up (+N nodes) and verify replication to/from newly added nodes
#   3. Scale down back to initial node count and verify live replication
#   4. Save database backup to S3 (defaults to local RustFS)
#   5. List backups in S3 and verify the new backup is present
#   6. Drop database, restore from S3 backup, and verify data on every node
#
# Usage:
#   ./scripts/test-e2e.sh [options]
#
# Examples:
#   ./scripts/test-e2e.sh
#   ./scripts/test-e2e.sh --scale-by 2
#   ./scripts/test-e2e.sh --keep --db my_e2e_db --backup-name my-e2e-snap

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./shared/capture_env_overrides.sh
source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
# shellcheck source=./shared/load_env.sh
source "${PROJECT_ROOT}/scripts/shared/load_env.sh"
# shellcheck source=./shared/validate_positive_int.sh
source "${PROJECT_ROOT}/scripts/shared/validate_positive_int.sh"
# shellcheck source=./shared/validate_sql_identifier.sh
source "${PROJECT_ROOT}/scripts/shared/validate_sql_identifier.sh"
# shellcheck source=./shared/validate_backup_name.sh
source "${PROJECT_ROOT}/scripts/shared/validate_backup_name.sh"
# shellcheck source=./shared/resolve_s3_config.sh
source "${PROJECT_ROOT}/scripts/shared/resolve_s3_config.sh"
# shellcheck source=./shared/run_playbook.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook.sh"

capture_env_overrides
load_env "${PROJECT_ROOT}"

readonly DEFAULT_E2E_DB="ch_cluster_e2e_test"

test_db="${DEFAULT_E2E_DB}"
backup_name="e2e-$(date -u +%Y%m%dT%H%M%SZ)"
scale_by="1"
keep_schema="false"

opt_endpoint=""
opt_bucket=""
opt_prefix=""
opt_region=""
opt_access_key=""
opt_secret_key=""
opt_url_style=""

print_usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  --db <database_name>    Isolated test database name (default: ${DEFAULT_E2E_DB})
  --backup-name <name>    Backup name to save/list/restore (default: e2e-<UTC timestamp>)
  --scale-by <N>          Number of nodes to add during scale-up (default: 1)
  --keep                  Keep the test database after the test finishes

Optional S3 overrides (forwarded to backup role; defaults to local compose RustFS):
  --endpoint <url>
  --bucket <name>
  --prefix <path>
  --region <region>
  --access-key <key>
  --secret-key <secret>
  --url-style <path|virtual>
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --db)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      test_db="$2"
      shift 2
      ;;
    --backup-name)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      backup_name="$2"
      shift 2
      ;;
    --scale-by)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      scale_by="$2"
      shift 2
      ;;
    --keep)
      keep_schema="true"
      shift
      ;;
    --endpoint)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_endpoint="$2"
      shift 2
      ;;
    --bucket)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_bucket="$2"
      shift 2
      ;;
    --prefix)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_prefix="$2"
      shift 2
      ;;
    --region)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_region="$2"
      shift 2
      ;;
    --access-key)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_access_key="$2"
      shift 2
      ;;
    --secret-key)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_secret_key="$2"
      shift 2
      ;;
    --url-style)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      opt_url_style="$2"
      shift 2
      ;;
    -h|--help)
      print_usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'." >&2
      print_usage >&2
      exit 1
      ;;
  esac
done

validate_sql_identifier "${test_db}" "--db"
validate_backup_name "${backup_name}"
validate_positive_int "${scale_by}" "--scale-by"

resolve_s3_config \
  "${opt_endpoint}" \
  "${opt_bucket}" \
  "${opt_prefix}" \
  "${opt_region}" \
  "${opt_access_key}" \
  "${opt_secret_key}" \
  "${opt_url_style}"

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(
  --output "${vars_file}"
  --var "test_db=${test_db}"
  --var "backup_name=${backup_name}"
  --int-var "scale_by=${scale_by}"
  --bool-var "test_keep=${keep_schema}"
)

if [[ -n "${opt_endpoint}" ]]; then
  json_args+=(--var "cli_s3_endpoint=${opt_endpoint}")
fi
if [[ -n "${opt_bucket}" ]]; then
  json_args+=(--var "cli_s3_bucket=${opt_bucket}")
fi
if [[ -n "${opt_prefix}" ]]; then
  json_args+=(--var "cli_s3_prefix=${opt_prefix}")
fi
if [[ -n "${opt_region}" ]]; then
  json_args+=(--var "cli_s3_region=${opt_region}")
fi
if [[ -n "${opt_access_key}" ]]; then
  json_args+=(--var "cli_s3_access_key=${opt_access_key}")
fi
if [[ -n "${opt_secret_key}" ]]; then
  json_args+=(--var "cli_s3_secret_key=${opt_secret_key}")
fi
if [[ -n "${opt_url_style}" ]]; then
  json_args+=(--var "cli_s3_url_style=${opt_url_style}")
fi

for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook "${PROJECT_ROOT}" "ansible/playbooks/test_e2e.yml" -e "@${vars_file}"
