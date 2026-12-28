#!/usr/bin/env bash
# Shared helper: executes an Ansible playbook that writes structured output to result_output_file,
# suppressing Ansible chatter on success and emitting captured logs on failure.
#
# Usage (sourced by operational scripts):
#   source "${PROJECT_ROOT}/scripts/shared/run_playbook_captured.sh"
#   run_playbook_captured "${PROJECT_ROOT}" "ansible/playbooks/status.yml" -e "@${vars_file}"

# Runs ansible-playbook with -e result_output_file=<temp_file>, prints output on success,
# or prints the captured Ansible log to stderr and returns the exact non-zero exit code.
# Params:
#   $1     - project_root: path to the clickhouse-cluster-toolkit directory
#   $2     - playbook_path: relative (from project_root) or absolute path to playbook
#   $3..$N - extra_args: additional arguments passed to ansible-playbook
run_playbook_captured() {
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

  local base_tmp="${TMPDIR:-/tmp}"
  base_tmp="${base_tmp%/}"
  local output_file
  local log_file
  output_file="$(mktemp "${base_tmp}/ch-ansible-out.XXXXXX")"
  log_file="$(mktemp "${base_tmp}/ch-ansible-log.XXXXXX")"
  chmod 0600 "${output_file}" "${log_file}"

  local ansible_args=(-i "${inventory_path}")
  if [[ -n "${ANSIBLE_LIMIT:-}" ]]; then
    ansible_args+=(--limit "${ANSIBLE_LIMIT}")
  fi

  if [[ -n "${ANSIBLE_EXTRA_ARGS:-}" ]]; then
    local extra_split=()
    read -r -a extra_split <<< "${ANSIBLE_EXTRA_ARGS}" || true
    ansible_args+=(${extra_split[@]+"${extra_split[@]}"})
  fi

  ansible_args+=(-e "result_output_file=${output_file}" "$@" "${playbook_path}")

  local rc=0
  if ansible-playbook "${ansible_args[@]}" >"${log_file}" 2>&1; then
    if [[ -f "${output_file}" ]]; then
      cat "${output_file}"
    fi
    rm -f "${output_file}" "${log_file}"
    return 0
  else
    rc=$?
    if [[ -s "${log_file}" ]]; then
      cat "${log_file}" >&2
    fi
    rm -f "${output_file}" "${log_file}"
    return "${rc}"
  fi
}
