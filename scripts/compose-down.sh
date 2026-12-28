#!/usr/bin/env bash
# Stops and removes the ClickHouse cluster containers and network via Ansible.
# Optionally removes Docker volumes (-v|--volumes) and resets generated topology files (--reset).
#
# Usage:
#   ./scripts/compose-down.sh [-v|--volumes] [--reset]
#
# Examples:
#   ./scripts/compose-down.sh
#   ./scripts/compose-down.sh -v
#   ./scripts/compose-down.sh --volumes --reset

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./shared/capture_env_overrides.sh
source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
# shellcheck source=./shared/load_env.sh
source "${PROJECT_ROOT}/scripts/shared/load_env.sh"
# shellcheck source=./shared/run_playbook.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook.sh"

capture_env_overrides
load_env "${PROJECT_ROOT}"

remove_volumes="false"
reset_generated="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--volumes)
      remove_volumes="true"
      shift
      ;;
    --reset)
      reset_generated="true"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [-v|--volumes] [--reset]"
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'. Usage: $0 [-v|--volumes] [--reset]" >&2
      exit 1
      ;;
  esac
done

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(
  --output "${vars_file}"
  --bool-var "remove_volumes=${remove_volumes}"
  --bool-var "reset_generated=${reset_generated}"
)
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook "${PROJECT_ROOT}" "ansible/playbooks/compose_down.yml" -e "@${vars_file}"
