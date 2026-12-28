#!/usr/bin/env bash
# Shared helper: resolves the Ansible inventory path from ANSIBLE_INVENTORY or TARGET_ENV.
#
# Usage (sourced by Ansible runner helpers):
#   source "${PROJECT_ROOT}/scripts/shared/resolve_ansible_inventory.sh"
#   inventory_path="$(resolve_ansible_inventory "${PROJECT_ROOT}")"

# Prints the resolved inventory file path and exits 1 on invalid TARGET_ENV or missing file.
# Params:
#   $1 - project_root: path to the clickhouse-cluster-toolkit directory
resolve_ansible_inventory() {
  local project_root="${1:?project_root is required}"

  if [[ -n "${ANSIBLE_INVENTORY:-}" ]]; then
    if [[ ! -e "${ANSIBLE_INVENTORY}" ]]; then
      echo "Error: ANSIBLE_INVENTORY path does not exist: ${ANSIBLE_INVENTORY}" >&2
      return 1
    fi
    printf '%s\n' "${ANSIBLE_INVENTORY}"
    return 0
  fi

  local target_env="${TARGET_ENV:-local}"
  case "${target_env}" in
    local|vps)
      ;;
    *)
      echo "Error: TARGET_ENV must be 'local' or 'vps', got '${target_env}'." >&2
      return 1
      ;;
  esac

  local inventory_path="${project_root}/ansible/inventory/${target_env}/hosts.yml"
  if [[ ! -f "${inventory_path}" ]]; then
    echo "Error: Ansible inventory file not found: ${inventory_path}" >&2
    return 1
  fi

  printf '%s\n' "${inventory_path}"
}
