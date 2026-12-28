#!/usr/bin/env bash
# Shared helper: executes an Ansible playbook streaming stdout/stderr directly to the caller.
#
# Usage (sourced by operational scripts):
#   source "${PROJECT_ROOT}/scripts/shared/run_playbook.sh"
#   run_playbook "${PROJECT_ROOT}" "ansible/playbooks/compose_up.yml" -e "@${vars_file}"

# Runs ansible-playbook with resolved inventory, ANSIBLE_LIMIT, and ANSIBLE_EXTRA_ARGS.
# Params:
#   $1     - project_root: path to the clickhouse-cluster-toolkit directory
#   $2     - playbook_path: relative (from project_root) or absolute path to playbook
#   $3..$N - extra_args: additional arguments passed to ansible-playbook
run_playbook() {
  local project_root="${1:?project_root is required}"
  local playbook_arg="${2:?playbook_path is required}"
  shift 2

  local shared_dir="${project_root}/scripts/shared"
  # shellcheck source=./prepare_ansible_env.sh
  source "${shared_dir}/prepare_ansible_env.sh"
  # shellcheck source=./resolve_ansible_inventory.sh
  source "${shared_dir}/resolve_ansible_inventory.sh"

  prepare_ansible_env "${project_root}"

  local inventory_path
  inventory_path="$(resolve_ansible_inventory "${project_root}")" || return $?

  local playbook_path="${playbook_arg}"
  if [[ "${playbook_path}" != /* ]]; then
    playbook_path="${project_root}/${playbook_path}"
  fi

  local ansible_args=(-i "${inventory_path}")
  if [[ -n "${ANSIBLE_LIMIT:-}" ]]; then
    ansible_args+=(--limit "${ANSIBLE_LIMIT}")
  fi

  if [[ -n "${ANSIBLE_EXTRA_ARGS:-}" ]]; then
    local extra_split=()
    read -r -a extra_split <<< "${ANSIBLE_EXTRA_ARGS}" || true
    ansible_args+=(${extra_split[@]+"${extra_split[@]}"})
  fi

  ansible_args+=("$@" "${playbook_path}")

  ansible-playbook "${ansible_args[@]}"
}
