#!/usr/bin/env bash
# Scales down the ClickHouse cluster by removing highest-numbered replica node(s)
# via the Ansible scale_down playbook.
#
# Usage:
#   ./scripts/scale-down.sh [remove_count] [--purge-volumes]
#   ./scripts/scale-down.sh --to <target_node_count> [--purge-volumes]
#
# Examples:
#   ./scripts/scale-down.sh                         # Remove 1 node (e.g. 4 -> 3)
#   ./scripts/scale-down.sh 2                       # Remove 2 nodes (e.g. 5 -> 3)
#   ./scripts/scale-down.sh --to 2                  # Scale down to 2 total nodes
#   ./scripts/scale-down.sh 1 --purge-volumes       # Remove 1 node and delete its data volume

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./shared/capture_env_overrides.sh
source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
# shellcheck source=./shared/load_env.sh
source "${PROJECT_ROOT}/scripts/shared/load_env.sh"
# shellcheck source=./shared/validate_positive_int.sh
source "${PROJECT_ROOT}/scripts/shared/validate_positive_int.sh"
# shellcheck source=./shared/run_playbook.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook.sh"

capture_env_overrides
load_env "${PROJECT_ROOT}"

target_count=""
remove_count=""
purge_volumes="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --to)
      if [[ -n "${remove_count}" ]]; then
        echo "Error: Cannot combine remove_count with --to." >&2
        exit 1
      fi
      target_count="${2:-}"
      validate_positive_int "${target_count}" "target node count"
      shift 2
      ;;
    --purge-volumes)
      purge_volumes="true"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [remove_count | --to N] [--purge-volumes]"
      exit 0
      ;;
    *)
      if [[ -n "${target_count}" ]] || [[ -n "${remove_count}" ]]; then
        echo "Error: Unexpected argument '$1'. Usage: $0 [remove_count | --to N] [--purge-volumes]" >&2
        exit 1
      fi
      remove_count="$1"
      validate_positive_int "${remove_count}" "remove_count"
      shift
      ;;
  esac
done

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(
  --output "${vars_file}"
  --bool-var "purge_volumes=${purge_volumes}"
)
if [[ -n "${target_count}" ]]; then
  json_args+=(--int-var "cli_target_node_count=${target_count}")
else
  remove_count="${remove_count:-1}"
  json_args+=(--int-var "cli_remove_count=${remove_count}")
fi
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook "${PROJECT_ROOT}" "ansible/playbooks/scale_down.yml" -e "@${vars_file}"
