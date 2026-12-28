#!/usr/bin/env python3
"""Serializes CLI flags, typed vars, and captured caller env overrides into a 0600 JSON file.

Used by operational wrapper scripts to pass arbitrary strings (including SQL queries,
empty values, and secrets) safely to ansible-playbook via `-e @<path>`.

Example:
    python3 -B ./scripts/shared/write_vars_json.py \
      --output /tmp/vars.json \
      --int-var cli_node_count=3 \
      --bool-var purge_volumes=true \
      --var sql_query="SELECT 1" \
      --env-override CLICKHOUSE_PASSWORD=
"""

import argparse
import json
import os
import sys
from typing import Any, Dict, List


def _split_kv(raw: str) -> tuple[str, str]:
    """Splits a KEY=VALUE string on the first '='."""
    if "=" not in raw:
        raise ValueError(f"Expected KEY=VALUE, got {raw!r}")
    key, value = raw.split("=", 1)
    if not key:
        raise ValueError(f"Empty key in {raw!r}")
    return key, value


def _parse_bool(raw: str) -> bool:
    """Parses a boolean string ('true'/'false', '1'/'0', 'yes'/'no')."""
    lowered = raw.strip().lower()
    if lowered in ("true", "1", "yes"):
        return True
    if lowered in ("false", "0", "no"):
        return False
    raise ValueError(f"Invalid boolean value: {raw!r}")


def main() -> int:
    """CLI entry point for writing Ansible extra-vars JSON."""
    parser = argparse.ArgumentParser(description="Write Ansible extra-vars JSON file with 0600 permissions.")
    parser.add_argument("--output", required=True, help="Output JSON file path")
    parser.add_argument("--var", action="append", default=[], help="String variable KEY=VALUE")
    parser.add_argument("--int-var", action="append", default=[], help="Integer variable KEY=INT")
    parser.add_argument("--bool-var", action="append", default=[], help="Boolean variable KEY=BOOL")
    parser.add_argument("--list-item", action="append", default=[], help="Append item to list variable KEY=VALUE")
    parser.add_argument("--empty-list", action="append", default=[], help="Ensure list variable KEY exists as []")
    parser.add_argument("--env-override", action="append", default=[], help="Caller env override KEY=VALUE")
    args = parser.parse_args()

    payload: Dict[str, Any] = {}
    caller_env: Dict[str, str] = {}

    try:
        for item in args.var:
            key, value = _split_kv(item)
            payload[key] = value

        for item in args.int_var:
            key, value = _split_kv(item)
            payload[key] = int(value)

        for item in args.bool_var:
            key, value = _split_kv(item)
            payload[key] = _parse_bool(value)

        for key in args.empty_list:
            if not key:
                raise ValueError("Empty key in --empty-list")
            payload.setdefault(key, [])

        for item in args.list_item:
            key, value = _split_kv(item)
            existing: List[str] = payload.setdefault(key, [])
            if not isinstance(existing, list):
                raise ValueError(f"Variable {key!r} is not a list")
            existing.append(value)

        for item in args.env_override:
            key, value = _split_kv(item)
            caller_env[key] = value

        if caller_env:
            payload["caller_env"] = caller_env
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    fd = os.open(args.output, flags, 0o600)
    try:
        os.chmod(args.output, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False)
            handle.write("\n")
    except Exception:
        try:
            os.close(fd)
        except OSError:
            pass
        raise

    return 0


if __name__ == "__main__":
    sys.exit(main())
