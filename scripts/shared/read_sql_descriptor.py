#!/usr/bin/env python3
"""Reads a sql.yml resolve-mode JSON descriptor and emits NUL-delimited fields for bash.

Field order emitted to stdout (each terminated by '\\0'):
  0: is_remote ('true' or 'false')
  1: ansible_host
  2: ansible_port
  3: ansible_user
  4: ansible_ssh_private_key_file
  5: project_dir
  6: compose_project_name
  7: clickhouse_user
  8: clickhouse_password
  9: has_nodes_compose ('true' or 'false')
 10: docker_become ('true' or 'false')
 11: clickhouse_db
 12..N: individual arguments parsed via shlex.split(ansible_ssh_common_args)

Example:
    mapfile -d '' -t fields < <(python3 -B ./scripts/shared/read_sql_descriptor.py descriptor.json)
"""

import argparse
import json
import shlex
import sys
from typing import List


def _as_bool_str(value: object) -> str:
    """Converts a JSON boolean-like value to 'true' or 'false'."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return "true" if value.strip().lower() in ("true", "1", "yes") else "false"
    return "true" if bool(value) else "false"


def main() -> int:
    """CLI entry point for emitting NUL-delimited SQL descriptor fields."""
    parser = argparse.ArgumentParser(description="Parse sql.yml resolve descriptor JSON.")
    parser.add_argument("descriptor_path", nargs="?", help="Path to descriptor JSON (reads stdin if omitted)")
    args = parser.parse_args()

    if args.descriptor_path:
        with open(args.descriptor_path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    else:
        data = json.load(sys.stdin)

    ssh_common_raw = str(data.get("ansible_ssh_common_args") or "")
    ssh_common_args: List[str] = shlex.split(ssh_common_raw) if ssh_common_raw.strip() else []

    fields: List[str] = [
        _as_bool_str(data.get("is_remote", False)),
        str(data.get("ansible_host") or ""),
        str(data.get("ansible_port") or ""),
        str(data.get("ansible_user") or ""),
        str(data.get("ansible_ssh_private_key_file") or ""),
        str(data.get("project_dir") or ""),
        str(data.get("compose_project_name") or ""),
        str(data.get("clickhouse_user") or ""),
        str(data.get("clickhouse_password") or ""),
        _as_bool_str(data.get("has_nodes_compose", False)),
        _as_bool_str(data.get("docker_become", False)),
        str(data.get("clickhouse_db") or ""),
        *ssh_common_args,
    ]

    sys.stdout.buffer.write(b"".join(f"{item}\0".encode("utf-8") for item in fields))
    return 0


if __name__ == "__main__":
    sys.exit(main())
