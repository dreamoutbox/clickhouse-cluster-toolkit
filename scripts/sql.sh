#!/usr/bin/env bash
# Opens an interactive ClickHouse SQL console (clickhouse-client) inside a cluster node,
# similar to psql. Supports multi-line queries, node/database selection, one-off queries,
# and piped SQL input from stdin across both local and remote VPS targets via Ansible.
#
# Usage:
#   ./scripts/sql.sh [options] [-- <extra clickhouse-client args>]
#
# Examples:
#   ./scripts/sql.sh                          # Interactive console on clickhouse-node-1
#   ./scripts/sql.sh --node 2 --db little_eye # Connect to node 2 with database little_eye
#   ./scripts/sql.sh -q "SHOW DATABASES"      # Run a one-off query
#   cat init.sql | ./scripts/sql.sh           # Pipe SQL file into node 1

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
# shellcheck source=./shared/run_playbook_captured.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook_captured.sh"

caller_has_db="false"
if [[ -v CLICKHOUSE_DB ]]; then
  caller_has_db="true"
fi

capture_env_overrides
load_env "${PROJECT_ROOT}"

node_index="1"
database="${CLICKHOUSE_DB}"
db_set="false"
inline_query=""
extra_args=()

print_usage() {
  cat <<EOF
Usage: $0 [options] [-- <extra clickhouse-client args>]

Options:
  -n, --node <N>          Target replica index (1-based, default: 1)
  -d, --db <database>     Initial database (default: ${CLICKHOUSE_DB})
  -q, --query <sql>       Execute a single SQL query and exit
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--node)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      node_index="$2"
      shift 2
      ;;
    -d|--db)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      database="$2"
      db_set="true"
      shift 2
      ;;
    -q|--query)
      if [[ $# -lt 2 ]]; then
        echo "Error: $1 requires a value." >&2
        exit 1
      fi
      inline_query="$2"
      shift 2
      ;;
    -h|--help)
      print_usage
      exit 0
      ;;
    --)
      shift
      extra_args+=("$@")
      break
      ;;
    *)
      echo "Error: Unknown argument '$1'. Use '--' to forward raw clickhouse-client flags." >&2
      print_usage >&2
      exit 1
      ;;
  esac
done

validate_positive_int "${node_index}" "--node"
validate_sql_identifier "${database}" "--db"

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
descriptor_file=""
trap 'rm -f "${vars_file:-}" "${descriptor_file:-}"' EXIT

json_args=(
  --output "${vars_file}"
  --int-var "sql_node_index=${node_index}"
  --empty-list sql_extra_args
)
if [[ "${db_set}" == "true" || "${caller_has_db}" == "true" ]]; then
  json_args+=(--var "sql_database=${database}")
fi
for arg in ${extra_args[@]+"${extra_args[@]}"}; do
  json_args+=(--list-item "sql_extra_args=${arg}")
done
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

if [[ -n "${inline_query}" ]]; then
  json_args+=(
    --var "clickhouse_sql_mode=query"
    --var "sql_query=${inline_query}"
  )
  python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
  run_playbook_captured "${PROJECT_ROOT}" "ansible/playbooks/sql.yml" -e "@${vars_file}"
  exit $?
fi

json_args+=(--var "clickhouse_sql_mode=resolve")
python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"

descriptor_file="$(mktemp "${base_tmp}/ch-sql-desc.XXXXXX")"
chmod 0600 "${descriptor_file}"

rc=0
run_playbook_captured "${PROJECT_ROOT}" "ansible/playbooks/sql.yml" -e "@${vars_file}" < /dev/null > "${descriptor_file}" || rc=$?
if ((rc != 0)); then
  exit "${rc}"
fi

mapfile -d '' -t sql_fields < <(python3 -B "${PROJECT_ROOT}/scripts/shared/read_sql_descriptor.py" "${descriptor_file}")
if ((${#sql_fields[@]} < 12)); then
  echo "Error: Invalid SQL connection descriptor returned by Ansible." >&2
  exit 1
fi

is_remote="${sql_fields[0]}"
desc_host="${sql_fields[1]}"
desc_port="${sql_fields[2]}"
desc_ssh_user="${sql_fields[3]}"
desc_ssh_key="${sql_fields[4]}"
desc_project_dir="${sql_fields[5]}"
desc_compose_project_name="${sql_fields[6]}"
desc_user="${sql_fields[7]}"
desc_password="${sql_fields[8]}"
has_nodes_compose="${sql_fields[9]}"
docker_become="${sql_fields[10]}"
desc_db="${sql_fields[11]}"

compose_cmd=()
if [[ "${docker_become}" == "true" ]]; then
  compose_cmd+=(sudo)
fi
compose_cmd+=(
  docker compose
  --project-directory "${desc_project_dir}"
  -p "${desc_compose_project_name}"
  -f "${desc_project_dir}/docker-compose.yml"
)
if [[ "${has_nodes_compose}" == "true" ]]; then
  compose_cmd+=(-f "${desc_project_dir}/generated/docker-compose.nodes.yml")
fi
compose_cmd+=(exec)
if [[ ! -t 0 ]]; then
  compose_cmd+=(-T)
fi
compose_cmd+=(
  "clickhouse-node-${node_index}"
  clickhouse-client
  --user "${desc_user}"
)
if [[ -n "${desc_db}" ]]; then
  compose_cmd+=(--database "${desc_db}")
fi
compose_cmd+=(--multiline)
if [[ -n "${desc_password}" ]]; then
  compose_cmd+=(--password "${desc_password}")
fi
if ((${#extra_args[@]} > 0)); then
  compose_cmd+=("${extra_args[@]}")
fi

# Clean up temp files explicitly because exec replaces this shell process (EXIT trap will not run).
rm -f "${vars_file}" "${descriptor_file}"

if [[ "${is_remote}" == "false" ]]; then
  exec "${compose_cmd[@]}"
fi

ssh_cmd=(ssh)
if [[ -t 0 && -t 1 ]]; then
  ssh_cmd+=(-t)
fi
if [[ -n "${desc_port}" ]]; then
  ssh_cmd+=(-p "${desc_port}")
fi
if [[ -n "${desc_ssh_key}" ]]; then
  ssh_cmd+=(-i "${desc_ssh_key}")
fi
if ((${#sql_fields[@]} > 12)); then
  ssh_cmd+=("${sql_fields[@]:12}")
fi

ssh_target="${desc_host}"
if [[ -n "${desc_ssh_user}" ]]; then
  ssh_target="${desc_ssh_user}@${desc_host}"
fi

printf -v remote_cmd '%q ' "${compose_cmd[@]}"
exec "${ssh_cmd[@]}" "${ssh_target}" "${remote_cmd}"
