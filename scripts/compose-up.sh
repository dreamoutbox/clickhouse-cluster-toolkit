#!/usr/bin/env bash
# Brings up the 3-node ClickHouse Keeper ensemble, RustFS S3, and ClickHouse Server cluster
# by delegating to the Ansible compose_up playbook.
#
# Usage:
#   ./scripts/compose-up.sh [--nodes N]
#
# Examples:
#   ./scripts/compose-up.sh
#   ./scripts/compose-up.sh --nodes 3
#   TARGET_ENV=vps ./scripts/compose-up.sh --nodes 5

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

target_nodes=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --nodes)
      if [[ $# -lt 2 ]]; then
        echo "Error: --nodes requires a value." >&2
        exit 1
      fi
      target_nodes="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--nodes N]"
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'. Usage: $0 [--nodes N]" >&2
      exit 1
      ;;
  esac
done

if [[ -n "${target_nodes}" ]]; then
  validate_positive_int "${target_nodes}" "nodes"
fi

base_tmp="${TMPDIR:-/tmp}"
base_tmp="${base_tmp%/}"
vars_file="$(mktemp "${base_tmp}/ch-vars.XXXXXX")"
trap 'rm -f "${vars_file:-}"' EXIT

json_args=(--output "${vars_file}")
if [[ -n "${target_nodes}" ]]; then
  json_args+=(--int-var "cli_node_count=${target_nodes}")
fi
for kv in ${CAPTURED_ENV_OVERRIDES[@]+"${CAPTURED_ENV_OVERRIDES[@]}"}; do
  json_args+=(--env-override "${kv}")
done

python3 -B "${PROJECT_ROOT}/scripts/shared/write_vars_json.py" "${json_args[@]}"
run_playbook "${PROJECT_ROOT}" "ansible/playbooks/compose_up.yml" -e "@${vars_file}"
