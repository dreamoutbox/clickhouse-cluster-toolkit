#!/usr/bin/env bash
# Shared helper: captures explicitly set caller environment variables BEFORE load_env runs,
# so local .env defaults never override a remote VPS's .env while explicit caller overrides
# (including intentionally empty ones such as CLICKHOUSE_PASSWORD="") are preserved.
#
# Usage (sourced by operational scripts before calling load_env):
#   source "${PROJECT_ROOT}/scripts/shared/capture_env_overrides.sh"
#   capture_env_overrides

# Populates the global CAPTURED_ENV_OVERRIDES array with KEY=VALUE pairs for set env vars.
# Params:
#   none
capture_env_overrides() {
  CAPTURED_ENV_OVERRIDES=()

  local tracked_vars=(
    COMPOSE_PROJECT_NAME
    CLICKHOUSE_IMAGE
    CLICKHOUSE_KEEPER_IMAGE
    CLUSTER_NAME
    DEFAULT_NODE_COUNT
    HTTP_PORT_BASE
    NATIVE_PORT_BASE
    CLICKHOUSE_DB
    CLICKHOUSE_USER
    CLICKHOUSE_PASSWORD
    CLICKHOUSE_CLUSTER_SECRET
    RUSTFS_IMAGE
    RUSTFS_API_PORT
    RUSTFS_CONSOLE_PORT
    RUSTFS_ACCESS_KEY
    RUSTFS_SECRET_KEY
    RUSTFS_BUCKET
    BACKUP_S3_PREFIX
    BACKUP_S3_REGION
    S3_ENDPOINT
    S3_BUCKET
    S3_PREFIX
    S3_REGION
    AWS_REGION
    AWS_DEFAULT_REGION
    S3_ACCESS_KEY
    AWS_ACCESS_KEY_ID
    S3_SECRET_KEY
    AWS_SECRET_ACCESS_KEY
    S3_URL_STYLE
  )

  local var_name
  for var_name in "${tracked_vars[@]}"; do
    if [[ -v "${var_name}" ]]; then
      CAPTURED_ENV_OVERRIDES+=("${var_name}=${!var_name}")
    fi
  done
}
