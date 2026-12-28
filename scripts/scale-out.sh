#!/usr/bin/env bash
# Scales out the ClickHouse cluster by adding replica nodes without restarting existing nodes
# by delegating to the Ansible scale_out playbook.
#
# Usage:
#   ./scripts/scale-out.sh [add_count]
#   ./scripts/scale-out.sh --to <target_node_count>
#
# Examples:
#   ./scripts/scale-out.sh           # Add 1 node (e.g. 3 -> 4)
#   ./scripts/scale-out.sh 2         # Add 2 nodes (e.g. 3 -> 5)
#   ./scripts/scale-out.sh --to 6    # Scale out to 6 total nodes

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
add_count=""

case "${1:-}" in
  "")
    add_count="1"
    ;;
  --to)
    target_count="${2:-}"
    validate_positive_int "${target_count}" "target node count"
    if [[ $# -gt 2 ]]; then
      echo "Error: Unexpected argument '$3'. Usage: $0 [add_count | --to N]" >&2
      exit 1
    fi
    ;;
  -h|--help)
    echo "Usage: $0 [add_count | --to N]"
    exit 0
    ;;
  *)
    add_count="$1"
    validate_positive_int "${add_count}" "add_count"
    if [[ $# -gt 1 ]]; then
      echo "Error: Unexpected argument '$2'. Usage: $0 [add_count | --to N]" >&2
      exit 1
    fi
    ;;
esac

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(--output "${vars_file}")
if [[ -n "${target_count}" ]]; then
  json_args+=(--int-var "cli_target_node_count=${target_count}")
else
  json_args+=(--int-var "cli_add_count=${add_count}")
fi
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook "${PROJECT_ROOT}" "ansible/playbooks/scale_out.yml" -e "@${vars_file}"
