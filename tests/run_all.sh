#!/usr/bin/env bash
# Runs the complete offline verification suite for the ClickHouse cluster Ansible toolkit.
# Executes Ansible syntax/inventory checks, CLI delegation tests, offline topology rendering tests,
# and Python S3 helper unit tests without requiring a Docker daemon.
#
# Usage:
#   ./tests/run_all.sh
#
# Example:
#   ./tests/run_all.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

suites=(
  "Ansible & static syntax|${SCRIPT_DIR}/test_ansible_syntax.sh"
  "CLI parsing & Ansible delegation|${SCRIPT_DIR}/test_cli_delegation.sh"
  "Offline topology playbook rendering|${SCRIPT_DIR}/test_topology_playbook.sh"
  "Runtime playbook regression checks|${SCRIPT_DIR}/test_playbooks_runtime.sh"
  "S3 helper Python unit tests|python3 -B -m unittest discover -s ${SCRIPT_DIR} -p test_*.py -v"
)

passed=0
total="${#suites[@]}"

for entry in "${suites[@]}"; do
  IFS='|' read -r label cmd <<< "${entry}"
  echo "============================================================"
  echo "Running: ${label}"
  echo "============================================================"
  # Split intentional command + args cleanly without eval.
  read -r -a cmd_parts <<< "${cmd}"
  "${cmd_parts[@]}"
  passed=$((passed + 1))
  echo ""
done

echo "============================================================"
echo "ALL OFFLINE SUITES PASSED (${passed}/${total})"
echo "============================================================"
