#!/usr/bin/env bash
# Displays container status, active ClickHouse cluster topology, and Keeper connectivity
# by delegating to the Ansible status playbook.
#
# Usage:
#   ./scripts/status.sh
#
# Example:
#   ./scripts/status.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./shared/capture_env_overrides.sh
source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
# shellcheck source=./shared/load_env.sh
source "${PROJECT_ROOT}/scripts/shared/load_env.sh"
# shellcheck source=./shared/run_playbook_captured.sh
source "${PROJECT_ROOT}/scripts/shared/run_playbook_captured.sh"

capture_env_overrides
load_env "${PROJECT_ROOT}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      echo "Usage: $0"
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'. Usage: $0" >&2
      exit 1
      ;;
  esac
done

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(--output "${vars_file}")
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook_captured "${PROJECT_ROOT}" "ansible/playbooks/status.yml" -e "@${vars_file}"
