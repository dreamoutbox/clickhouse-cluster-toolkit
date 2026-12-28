#!/usr/bin/env bash
# Shared helper: prepares Ansible environment variables so playbooks run reliably
# even when ~/.ansible is read-only or shared across users on /tmp.
#
# Usage (sourced by Ansible runner helpers):
#   source "${PROJECT_ROOT}/scripts/shared/prepare_ansible_env.sh"
#   prepare_ansible_env "${PROJECT_ROOT}"

# Exports ANSIBLE_CONFIG and ensures writable per-UID ANSIBLE_HOME / ANSIBLE_LOCAL_TEMP.
# Params:
#   $1 - project_root: path to the clickhouse-cluster-toolkit directory
prepare_ansible_env() {
  local project_root="${1:?project_root is required}"
  export ANSIBLE_CONFIG="${project_root}/ansible.cfg"

  local is_ansible_home_writable="false"
  if [[ -n "${HOME:-}" ]]; then
    if [[ -d "${HOME}/.ansible" ]]; then
      if [[ -w "${HOME}/.ansible" ]]; then
        is_ansible_home_writable="true"
      fi
    elif [[ -d "${HOME}" && -w "${HOME}" ]]; then
      is_ansible_home_writable="true"
    fi
  fi

  local base_tmp="${TMPDIR:-/tmp}"
  base_tmp="${base_tmp%/}"
  local user_ansible_dir="${base_tmp}/clickhouse-ansible-$(id -u)"

  if [[ "${is_ansible_home_writable}" == "false" || -z "${ANSIBLE_HOME:-}" ]]; then
    mkdir -p "${user_ansible_dir}"
    chmod 0700 "${user_ansible_dir}"
    if [[ "${is_ansible_home_writable}" == "false" ]]; then
      export ANSIBLE_HOME="${user_ansible_dir}"
    else
      export ANSIBLE_HOME="${ANSIBLE_HOME:-${user_ansible_dir}}"
    fi
  fi

  if [[ "${is_ansible_home_writable}" == "false" || -z "${ANSIBLE_LOCAL_TEMP:-}" ]]; then
    mkdir -p "${user_ansible_dir}/tmp"
    chmod 0700 "${user_ansible_dir}" "${user_ansible_dir}/tmp"
    if [[ "${is_ansible_home_writable}" == "false" ]]; then
      export ANSIBLE_LOCAL_TEMP="${user_ansible_dir}/tmp"
    else
      export ANSIBLE_LOCAL_TEMP="${ANSIBLE_LOCAL_TEMP:-${user_ansible_dir}/tmp}"
    fi
  fi

  if [[ "${is_ansible_home_writable}" == "false" || -z "${ANSIBLE_SSH_CONTROL_PATH_DIR:-}" ]]; then
    mkdir -p "${user_ansible_dir}/cp"
    chmod 0700 "${user_ansible_dir}" "${user_ansible_dir}/cp"
    if [[ "${is_ansible_home_writable}" == "false" ]]; then
      export ANSIBLE_SSH_CONTROL_PATH_DIR="${user_ansible_dir}/cp"
    else
      export ANSIBLE_SSH_CONTROL_PATH_DIR="${ANSIBLE_SSH_CONTROL_PATH_DIR:-${user_ansible_dir}/cp}"
    fi
  fi
}
