# ClickHouse Cluster Toolkit

Self-contained ClickHouse cluster toolkit powered by Docker Compose and Ansible playbooks, supporting dynamic scale-out, scale-down, S3 backups, and both **local dev** and **remote VPS** targets.

## Architecture

- **Ansible Orchestration**: All operational scripts under `scripts/*.sh` delegate to `ansible/playbooks/*.yml` (using only `ansible.builtin` modules), targeting either local Docker (`TARGET_ENV=local`, default) or a remote VPS (`TARGET_ENV=vps`).
- **Coordination**: 3-node standalone ClickHouse Keeper ensemble (`clickhouse-keeper-1..3`, Raft quorum on port `9234`, client TCP on port `9181`). Decoupled from ClickHouse Server nodes so scaling server replicas never disturbs Keeper quorum.
- **ClickHouse Server**: 1 shard x N replicas (default `3`: `clickhouse-node-1..3`), configured with `internal_replication=true`, shared `<secret>`, macros (`{cluster}`, `{shard}`, `{replica}`), and default `ReplicatedMergeTree` paths.
- **Object Storage (Backups)**: Built-in **RustFS** S3-compatible service (`rustfs`, API on host port `9100`, Console on `9101`) with automatic bucket provisioning (`clickhouse-backups`). `./scripts/backup.sh` defaults to this RustFS instance and also supports external S3 endpoints.
- **Dynamic Scaling**: Playbooks regenerate `./generated/docker-compose.nodes.yml` and per-node `./generated/config/node-<i>/` directories, apply changes via Docker Compose, and live-reload cluster configuration (`SYSTEM RELOAD CONFIG`) without restarting existing nodes.

## Prerequisites

- Ansible (`ansible-playbook`, `ansible-core` 2.15+; no external Galaxy collections required)
- Docker Engine with Docker Compose v2 (`docker compose`) on the target host
- Bash 4+
- Python 3 (stdlib only, used for JSON extra-vars and S3 SigV4 bucket/list operations)

## Directory Layout

```text
clickhouse-cluster-toolkit/
├── .env.example                 # Environment template
├── ansible.cfg                  # Default local inventory & role path config
├── docker-compose.yml           # Static 3-node ClickHouse Keeper ensemble + RustFS + network
├── ansible/
│   ├── inventory/
│   │   ├── local/               # Default localhost inventory & group_vars
│   │   └── vps/                 # Remote VPS SSH inventory & group_vars
│   ├── playbooks/
│   │   ├── bootstrap_vps.yml    # Install Docker/Compose & sync project files to VPS
│   │   ├── compose_up.yml       # Start cluster, generate topology, ensure RustFS bucket
│   │   ├── compose_down.yml     # Stop cluster (-v, --reset)
│   │   ├── scale_out.yml        # Add replica node(s) live
│   │   ├── scale_down.yml       # Remove replica node(s) live & optionally purge volumes
│   │   ├── status.yml           # Inspect containers, system.clusters, and Keeper
│   │   ├── sql.yml              # One-off query or interactive/piped connection resolver
│   │   ├── backup.yml           # Save, list, and load S3 backups
│   │   ├── test.yml             # CRUD + replication verification across all nodes
│   │   └── test_e2e.yml         # Full 6-stage lifecycle verification
│   └── roles/                   # clickhouse_common, clickhouse_topology, clickhouse_cluster,
│                                # clickhouse_backup, clickhouse_test, vps_host
├── config/
│   ├── keeper/                  # Static Raft configs for keeper-1..3
│   └── server/common.xml        # Shared server config (Keeper endpoints, DDL, defaults)
├── generated/                   # Auto-generated compose + per-node configs (gitignored)
└── scripts/
    ├── compose-up.sh            # Start cluster (default 3 nodes, or --nodes N)
    ├── compose-down.sh          # Stop cluster (-v|--volumes, --reset)
    ├── scale-out.sh             # Add replica node(s) live
    ├── scale-down.sh            # Remove replica node(s) live
    ├── status.sh                # Inspect containers, system.clusters, and Keeper
    ├── sql.sh                   # Interactive ClickHouse SQL console (psql-like)
    ├── backup.sh                # Save, list, and load S3 backups (local RustFS or external S3)
    ├── test.sh                  # End-to-end CRUD + replication verification across all nodes
    ├── test-e2e.sh              # Full lifecycle test: CRUD -> scale-up -> scale-down -> backup -> list -> restore
    ├── container/               # Mounted container healthcheck scripts
    ├── shared/                  # Reusable helper functions & Ansible wrappers
    └── subs/                    # Sub-stage scripts & Python S3 SigV4 helpers
```

## Quick Start

1. (Optional) Customize settings:
   ```bash
   cp .env.example .env
   ```

2. Start the 3-node cluster:
   ```bash
   ./scripts/compose-up.sh
   ```

3. Verify cluster and Keeper status, then run the CRUD replication test:
   ```bash
   ./scripts/status.sh
   ./scripts/test.sh
   ```

4. Connect to any node:
   ```bash
   # HTTP interface (node 1)
   curl "http://localhost:8123/?query=SELECT+hostName(),+version()"

   # Native CLI (node 1)
   docker compose -p clickhouse-cluster -f docker-compose.yml -f generated/docker-compose.nodes.yml \
     exec clickhouse-node-1 clickhouse-client
   ```

## Port Mapping

Ports increment linearly from `HTTP_PORT_BASE` (`8123`) and `NATIVE_PORT_BASE` (`9000`):

| Service | HTTP Port | Native TCP Port |
| --- | --- | --- |
| `clickhouse-node-1` | `8123` | `9000` |
| `clickhouse-node-2` | `8124` | `9001` |
| `clickhouse-node-3` | `8125` | `9002` |
| `clickhouse-node-N` | `8123 + N - 1` | `9000 + N - 1` |
| `rustfs` | `9100` (S3 API) | `9101` (Web Console) |

## Scripts Reference

### Start Cluster
```bash
# Start with current persisted node count (default 3)
./scripts/compose-up.sh

# Start with a specific node count
./scripts/compose-up.sh --nodes 4
```

### Scale Out
Adds new replica node(s), updates `cluster.xml`, starts only the new container(s), and live-reloads config on all running nodes:
```bash
# Add 1 node (e.g. 3 -> 4)
./scripts/scale-out.sh

# Add 2 nodes (e.g. 3 -> 5)
./scripts/scale-out.sh 2

# Scale out to an exact total
./scripts/scale-out.sh --to 6
```

### Scale Down
Updates `cluster.xml` and reloads remaining nodes first, then stops and removes the highest-numbered node(s) (minimum 1 node):
```bash
# Remove 1 node (e.g. 4 -> 3)
./scripts/scale-down.sh

# Remove 2 nodes (e.g. 5 -> 3)
./scripts/scale-down.sh 2

# Scale down to an exact total
./scripts/scale-down.sh --to 2

# Remove node(s) and also delete their Docker data volumes
./scripts/scale-down.sh 1 --purge-volumes
```

### Status
```bash
./scripts/status.sh
```

### Interactive SQL Console
Opens `clickhouse-client` inside a cluster node with multi-line mode enabled (like `psql`):
```bash
# Connect to clickhouse-node-1 (default database)
./scripts/sql.sh

# Connect to a specific node and database
./scripts/sql.sh --node 2 --db little_eye

# Run a one-off query or pipe a SQL file
./scripts/sql.sh -q "SHOW DATABASES"
cat init.sql | ./scripts/sql.sh
```

### Backups (Save / List / Load via S3)
Uses ClickHouse native `BACKUP ... ON CLUSTER` and `RESTORE ... ON CLUSTER` against S3. Defaults to the local compose `rustfs` service (`http://rustfs:9000`, bucket `clickhouse-backups`) when `--endpoint` and `S3_ENDPOINT` are not specified:

```bash
# Save all user databases to local RustFS (auto-generated UTC timestamp name)
./scripts/backup.sh save

# Save a specific database or table with a custom name
./scripts/backup.sh save --name pre-migration --db demo
./scripts/backup.sh save --name events-snap --table demo.events

# List available backups in local RustFS
./scripts/backup.sh list

# Load (restore) a backup from local RustFS
./scripts/backup.sh load pre-migration --db demo --drop-existing
./scripts/backup.sh load pre-migration --db demo --as-db demo_restored

# Upload / list / download against an external S3-compatible source
./scripts/backup.sh save --name prod-snap --db demo \
  --endpoint https://s3.ap-southeast-1.amazonaws.com \
  --bucket my-ch-backups --region ap-southeast-1 \
  --access-key AKIA... --secret-key ... --url-style virtual

./scripts/backup.sh list \
  --endpoint https://s3.ap-southeast-1.amazonaws.com \
  --bucket my-ch-backups --region ap-southeast-1 \
  --access-key AKIA... --secret-key ... --url-style virtual

./scripts/backup.sh load prod-snap --db demo --drop-existing \
  --endpoint https://s3.ap-southeast-1.amazonaws.com \
  --bucket my-ch-backups --region ap-southeast-1 \
  --access-key AKIA... --secret-key ... --url-style virtual
```

External S3 settings can also be provided via environment variables (`S3_ENDPOINT`, `S3_BUCKET`, `S3_PREFIX`, `S3_REGION` / `AWS_REGION`, `S3_ACCESS_KEY` / `AWS_ACCESS_KEY_ID`, `S3_SECRET_KEY` / `AWS_SECRET_ACCESS_KEY`, `S3_URL_STYLE`).

### Test Cluster (CRUD & Replication)
Creates an isolated test database (`ch_cluster_crud_test`), inserts from multiple nodes, runs `UPDATE` and `DELETE` mutations, verifies identical results on every active replica, and drops the test database automatically on exit:
```bash
# Run full CRUD replication test and clean up
./scripts/test.sh

# Keep the test database afterwards for manual inspection
./scripts/test.sh --keep

# Use a custom test database name
./scripts/test.sh --db my_crud_check
```

### Full End-to-End Lifecycle Test
Runs the full verification pipeline in sequence: CRUD replication -> scale up -> scale down -> save backup -> list backups -> drop DB & restore from backup -> verify restored rows on every node:
```bash
# Run full lifecycle test against local RustFS and clean up automatically
./scripts/test-e2e.sh

# Scale up by 2 nodes during the test
./scripts/test-e2e.sh --scale-by 2

# Keep the test database afterwards or override backup S3 target
./scripts/test-e2e.sh --keep --backup-name e2e-check
```

### Stop Cluster
```bash
# Stop containers (preserves data volumes and node count)
./scripts/compose-down.sh

# Stop containers and delete all data volumes
./scripts/compose-down.sh -v

# Stop containers, delete volumes, and reset generated files back to default 3 nodes
./scripts/compose-down.sh -v --reset
```

## Verifying Replication

### Option A: Replicated Database (Recommended for Dynamic Scale-Out)

Using `ENGINE = Replicated` lets a newly scaled-out node automatically sync all existing tables and data as soon as you attach it to the database:

```sql
-- Run on clickhouse-node-1
CREATE DATABASE demo ON CLUSTER ch_cluster
ENGINE = Replicated('/clickhouse/databases/demo', '{shard}', '{replica}');

CREATE TABLE demo.events
(
    id UInt64,
    created_at DateTime DEFAULT now(),
    payload String
)
ENGINE = ReplicatedMergeTree
ORDER BY id;

INSERT INTO demo.events (id, payload) VALUES (1, 'hello'), (2, 'cluster');
```

Query from `clickhouse-node-2` or `clickhouse-node-3` (`http://localhost:8124` or `8125`):
```sql
SELECT hostName(), * FROM demo.events ORDER BY id;
```

After running `./scripts/scale-out.sh` to add `clickhouse-node-4`, run once on `clickhouse-node-4` to join the replicated database and pull all tables + data automatically:
```sql
CREATE DATABASE IF NOT EXISTS demo
ENGINE = Replicated('/clickhouse/databases/demo', '{shard}', '{replica}');
```

### Option B: Standard `ON CLUSTER` ReplicatedMergeTree

```sql
CREATE TABLE default.logs ON CLUSTER ch_cluster
(
    ts DateTime DEFAULT now(),
    level LowCardinality(String),
    message String
)
ENGINE = ReplicatedMergeTree
ORDER BY ts;

INSERT INTO default.logs (level, message) VALUES ('INFO', 'replicated across all nodes');
```

## Scaling Notes

- **Scale-out**: Existing nodes stay online without restarting. `system.clusters` updates immediately after `SYSTEM RELOAD CONFIG`.
- **Scale-down**: By default, removed nodes' Docker volumes are retained so scaling back out recovers local state quickly. Pass `--purge-volumes` to delete them.
- **Retiring ReplicatedMergeTree replicas permanently**: If you permanently remove a replica (e.g. `clickhouse-node-4`) and want to clear its stale metadata from ClickHouse Keeper, run on any remaining node:
  ```sql
  SYSTEM DROP REPLICA 'clickhouse-node-4' FROM DATABASE demo;
  ```

## Configuration (`.env`)

| Variable | Default | Description |
| --- | --- | --- |
| `COMPOSE_PROJECT_NAME` | `clickhouse-cluster` | Docker Compose project prefix |
| `CLICKHOUSE_IMAGE` | `clickhouse/clickhouse-server:24.8` | ClickHouse Server image |
| `CLICKHOUSE_KEEPER_IMAGE` | `clickhouse/clickhouse-keeper:24.8` | ClickHouse Keeper image |
| `CLUSTER_NAME` | `ch_cluster` | Logical cluster name in `remote_servers` |
| `DEFAULT_NODE_COUNT` | `3` | Initial replica count when no state exists |
| `HTTP_PORT_BASE` | `8123` | Host HTTP port for `clickhouse-node-1` |
| `NATIVE_PORT_BASE` | `9000` | Host Native TCP port for `clickhouse-node-1` |
| `CLICKHOUSE_DB` | `default` | Initial database name |
| `CLICKHOUSE_USER` | `default` | Client username |
| `CLICKHOUSE_PASSWORD` | *(empty)* | Client password |
| `CLICKHOUSE_CLUSTER_SECRET` | `ch_cluster_local_secret` | Inter-node cluster authentication secret |
| `RUSTFS_IMAGE` | `rustfs/rustfs:latest` | RustFS S3-compatible server image |
| `RUSTFS_API_PORT` | `9100` | Host port for RustFS S3 API (container `9000`) |
| `RUSTFS_CONSOLE_PORT` | `9101` | Host port for RustFS Web Console (container `9001`) |
| `RUSTFS_ACCESS_KEY` | `rustfsadmin` | RustFS root access key |
| `RUSTFS_SECRET_KEY` | `rustfsadmin` | RustFS root secret key |
| `RUSTFS_BUCKET` | `clickhouse-backups` | Default RustFS bucket created on startup |
| `BACKUP_S3_PREFIX` | `backups` | Default key prefix inside the backup bucket |
| `BACKUP_S3_REGION` | `us-east-1` | Default S3 signing region |

## Remote VPS Deployment (`TARGET_ENV=vps`)

Every script in `scripts/*.sh` supports switching between local dev and a remote VPS without changing CLI flags:

- `TARGET_ENV=local|vps` (default: `local`): selects `ansible/inventory/local/hosts.yml` or `ansible/inventory/vps/hosts.yml`.
- `ANSIBLE_INVENTORY=<path>`: overrides `TARGET_ENV` with a custom inventory file.
- VPS connection env vars read by `ansible/inventory/vps/`:
  - `VPS_HOST`: VPS IP or hostname (default in inventory: `203.0.113.10`)
  - `VPS_USER`: SSH login user (default: `ubuntu`)
  - `VPS_SSH_PORT`: SSH port (default: `22`)
  - `VPS_SSH_KEY`: path to SSH private key (optional)
  - `VPS_PROJECT_DIR`: remote project directory (default: `/opt/clickhouse-cluster`)
  - `VPS_DOCKER_BECOME`: set `true` if remote `docker compose` requires `sudo` (default: `false`)

1. Bootstrap Docker Engine, Compose v2, Python 3, and project files on a fresh VPS:
   ```bash
   VPS_HOST=203.0.113.10 VPS_USER=ubuntu VPS_SSH_KEY=~/.ssh/id_ed25519 \
     ansible-playbook -i ansible/inventory/vps/hosts.yml ansible/playbooks/bootstrap_vps.yml
   ```

2. Run any cluster operation against the VPS using the same script interface:
   ```bash
   export TARGET_ENV=vps
   export VPS_HOST=203.0.113.10
   export VPS_USER=ubuntu
   export VPS_SSH_KEY=~/.ssh/id_ed25519

   ./scripts/compose-up.sh --nodes 3
   ./scripts/status.sh
   ./scripts/scale-out.sh --to 5
   ./scripts/sql.sh -q "SELECT count() FROM system.clusters WHERE cluster = 'ch_cluster'"
   ./scripts/test.sh
   ./scripts/compose-down.sh -v --reset
   ```

Explicitly exported shell variables override the target host's `.env`, while local `.env` values are never pushed to override an existing VPS `.env`.

## Moving to a Standalone Repository

This directory has no external dependencies on a parent repository. To copy it to its own directory:

```bash
cp -r . ../new-clickhouse-cluster
cd ../new-clickhouse-cluster
git init
```
