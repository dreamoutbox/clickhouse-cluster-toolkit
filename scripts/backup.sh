#!/usr/bin/env bash
# Saves, lists, and loads ClickHouse cluster backups using S3-compatible storage via Ansible.
# Defaults to the local compose RustFS service when --endpoint (and S3_ENDPOINT) are not set,
# and supports uploading/downloading backups against any external S3-compatible endpoint.
#
# Usage:
#   ./scripts/backup.sh save [options]
#   ./scripts/backup.sh list [options]
#   ./scripts/backup.sh load <backup_name> [options]
#
# Examples:
#   ./scripts/backup.sh save
#   ./scripts/backup.sh save --name pre-migration --db demo
#   ./scripts/backup.sh list
#   ./scripts/backup.sh load pre-migration --db demo --drop-existing

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./shared/capture_env_overrides.sh
source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
# shellcheck source=./shared/load_env.sh
source "${PROJECT_ROOT}/scripts/shared/load_env.sh"
# shellcheck source=./shared/resolve_s3_config.sh
source "${PROJECT_ROOT}/scripts/shared/resolve_s3_config.sh"
# shellcheck source=./shared/validate_backup_name.sh
source "${PROJECT_ROOT}/scripts/shared/validate_backup_name.sh"
# shellcheck source=./shared/validate_sql_identifier.sh
source "${PROJECT_ROOT}/scripts/shared/validate_sql_identifier.sh"
# shellcheck source=./shared/validate_table_ref.sh
source "${PROJECT_ROOT}/scripts/shared/validate_table_ref.sh"
# shellcheck source=./shared/run_playbook.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook.sh"
# shellcheck source=./shared/run_playbook_captured.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook_captured.sh"

capture_env_overrides
load_env "${PROJECT_ROOT}"

print_usage() {
  cat <<EOF
Usage:
  $0 save [options]
  $0 list [options]
  $0 load <backup_name> [options]

Backup scope options (save / load):
  --name <name>           Backup name (save defaults to UTC timestamp; load accepts positional or --name)
  --all                   Back up or restore all user databases (default)
  --db <database>         Back up or restore a single database
  --table <db.table>      Back up or restore a single table
  --as-db <target_db>     (load + --db only) Restore database under a different name
  --allow-non-empty       (load only) Allow restoring into existing non-empty tables
  --drop-existing         (load + --db|--table only) Drop target DB/table ON CLUSTER before restoring

S3 target options (optional; defaults to local compose RustFS when --endpoint/S3_ENDPOINT is unset):
  --endpoint <url>        External S3 endpoint URL (env: S3_ENDPOINT)
  --bucket <name>         S3 bucket name (env: S3_BUCKET; default: ${RUSTFS_BUCKET})
  --prefix <path>         S3 key prefix (env: S3_PREFIX; default: ${BACKUP_S3_PREFIX})
  --region <region>       S3 signing region (env: S3_REGION / AWS_REGION; default: ${BACKUP_S3_REGION})
  --access-key <key>      S3 access key (env: S3_ACCESS_KEY / AWS_ACCESS_KEY_ID)
  --secret-key <secret>   S3 secret key (env: S3_SECRET_KEY / AWS_SECRET_ACCESS_KEY)
  --url-style <style>     URL addressing style: path | virtual (env: S3_URL_STYLE; default: path)
  -h, --help              Show this help message
EOF
}

command_name="${1:-}"
if [[ -z "${command_name}" || "${command_name}" == "-h" || "${command_name}" == "--help" ]]; then
  print_usage
  exit 0
fi
shift

backup_name=""
scope_type="all"
scope_target=""
scope_explicit="false"
as_db=""
allow_non_empty="false"
drop_existing="false"

opt_endpoint=""
opt_bucket=""
opt_prefix=""
opt_region=""
opt_access_key=""
opt_secret_key=""
opt_url_style=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      backup_name="$2"
      shift 2
      ;;
    --all)
      if [[ "${scope_explicit}" == "true" ]]; then
        echo "Error: Specify only one of --all, --db, or --table." >&2
        exit 1
      fi
      scope_type="all"
      scope_target=""
      scope_explicit="true"
      shift
      ;;
    --db)
      if [[ "${scope_explicit}" == "true" ]]; then
        echo "Error: Specify only one of --all, --db, or --table." >&2
        exit 1
      fi
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      scope_type="db"
      scope_target="$2"
      scope_explicit="true"
      shift 2
      ;;
    --table)
      if [[ "${scope_explicit}" == "true" ]]; then
        echo "Error: Specify only one of --all, --db, or --table." >&2
        exit 1
      fi
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      scope_type="table"
      scope_target="$2"
      scope_explicit="true"
      shift 2
      ;;
    --as-db)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      as_db="$2"
      shift 2
      ;;
    --allow-non-empty)
      allow_non_empty="true"
      shift
      ;;
    --drop-existing)
      drop_existing="true"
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
    -*)
      echo "Error: Unknown option '$1'." >&2
      print_usage >&2
      exit 1
      ;;
    *)
      if [[ "${command_name}" == "load" && -z "${backup_name}" ]]; then
        backup_name="$1"
        shift
      else
        echo "Error: Unexpected positional argument '$1'." >&2
        print_usage >&2
        exit 1
      fi
      ;;
  esac
done

case "${command_name}" in
  save|list|load)
    ;;
  *)
    echo "Error: Unknown command '${command_name}'. Expected 'save', 'list', or 'load'." >&2
    print_usage >&2
    exit 1
    ;;
esac

# Validate S3 CLI/env configuration early while letting Ansible resolve target .env defaults.
resolve_s3_config \
  "${opt_endpoint}" \
  "${opt_bucket}" \
  "${opt_prefix}" \
  "${opt_region}" \
  "${opt_access_key}" \
  "${opt_secret_key}" \
  "${opt_url_style}"

case "${command_name}" in
  save)
    if [[ -z "${backup_name}" ]]; then
      backup_name="$(date -u +%Y%m%dT%H%M%SZ)"
    fi
    validate_backup_name "${backup_name}"
    if [[ "${scope_type}" == "db" ]]; then
      validate_sql_identifier "${scope_target}" "--db"
    elif [[ "${scope_type}" == "table" ]]; then
      validate_table_ref "${scope_target}"
    fi
    ;;
  list)
    ;;
  load)
    if [[ -z "${backup_name}" ]]; then
      echo "Error: 'load' requires a backup name (positional or --name)." >&2
      exit 1
    fi
    validate_backup_name "${backup_name}"
    if [[ -n "${as_db}" && "${scope_type}" != "db" ]]; then
      echo "Error: --as-db can only be used together with --db." >&2
      exit 1
    fi
    case "${scope_type}" in
      all)
        if [[ "${drop_existing}" == "true" ]]; then
          echo "Error: --drop-existing requires --db or --table (not allowed with --all)." >&2
          exit 1
        fi
        ;;
      db)
        validate_sql_identifier "${scope_target}" "--db"
        if [[ -n "${as_db}" ]]; then
          validate_sql_identifier "${as_db}" "--as-db"
        fi
        ;;
      table)
        validate_table_ref "${scope_target}"
        ;;
    esac
    ;;
esac

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(
  --output "${vars_file}"
  --var "backup_action=${command_name}"
  --var "backup_name=${backup_name}"
  --var "backup_scope=${scope_type}"
  --var "backup_target=${scope_target}"
  --var "backup_as_db=${as_db}"
  --bool-var "backup_allow_non_empty=${allow_non_empty}"
  --bool-var "backup_drop_existing=${drop_existing}"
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

if [[ "${command_name}" == "list" ]]; then
  run_playbook_captured "${PROJECT_ROOT}" "ansible/playbooks/backup.yml" -e "@${vars_file}"
else
  run_playbook "${PROJECT_ROOT}" "ansible/playbooks/backup.yml" -e "@${vars_file}"
fi
