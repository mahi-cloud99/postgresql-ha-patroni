# PostgreSQL High Availability Cluster
## Automatic Failover using Patroni + etcd + HAProxy + Docker

---

## Architecture
```
                    ┌─────────────┐
                    │    etcd     │
                    │ (consensus) │
                    └──────┬──────┘
                           │
           ┌───────────────┼───────────────┐
           ▼               ▼               ▼
     ┌──────────┐    ┌──────────┐    ┌──────────┐
     │ Patroni  │    │ Patroni  │    │ Patroni  │
     │ pg-node1 │    │ pg-node2 │    │ pg-node3 │
     └──────────┘    └──────────┘    └──────────┘
                           │
                    ┌──────┴──────┐
                    │   HAProxy   │
                    │ port 5000   │ ← writes
                    │ port 5001   │ ← reads
                    │ port 8404   │ ← stats
                    └─────────────┘
```

---

## Project Structure
```
pg-patroni-cluster/
├── docker-compose.yml
├── .gitignore
├── README.md
├── etcd/
│   └── Dockerfile
├── haproxy/
│   └── haproxy.cfg
└── patroni/
    ├── Dockerfile
    ├── entrypoint.sh
    └── patroni.yml
```

---

## Prerequisites

- Docker Desktop installed and running
- 4GB RAM free minimum
- These ports must be free: 2379, 5000, 5001, 7432, 7433, 7434, 8081, 8082, 8083, 8404

---

## Setup Instructions

### Step 1 — Clone the repository
```bash
git clone https://github.com/YOUR_USERNAME/postgresql-ha-patroni.git
cd postgresql-ha-patroni
```

### Step 2 — Create your .env file
```bash
cp .env.example .env
```

Edit `.env` and set your passwords:
```
POSTGRES_PASSWORD=your_strong_password_here
REPLICATION_PASSWORD=your_replication_password_here
```

### Step 3 — Build and start the cluster
```bash
docker compose up --build -d
```

### Step 4 — Wait 60 seconds for cluster to initialize
```bash
sleep 60
```

### Step 5 — Verify cluster is healthy
```bash
docker exec -it pg-node1 patronictl -c /etc/patroni.yml list
```

Expected output:
```
+ Cluster: pg-cluster ---+----+-----+
| Member   | Role    | State   | TL | Lag |
+----------+---------+---------+----+-----+
| pg-node1 | Replica | running |  1 |   0 |
| pg-node2 | Leader  | running |  1 |     |
| pg-node3 | Replica | running |  1 |   0 |
+----------+---------+---------+----+-----+
```

---

## Configuration Files Explained

### docker-compose.yml
Defines all 5 services and how they connect.
```yaml
networks:
  patroni_net:
    driver: bridge
# All containers share this network
# They can reach each other by container name (pg-node1, pg-node2 etc)

volumes:
  pg_node1_data:   # Persistent storage for node1 data
  pg_node2_data:   # Persistent storage for node2 data
  pg_node3_data:   # Persistent storage for node3 data
  etcd_data:       # Persistent storage for etcd data

services:
  etcd:
    build:
      context: ./etcd        # Uses etcd/Dockerfile
    healthcheck:
      test: etcdctl endpoint health
      interval: 10s
      retries: 5
    # PostgreSQL nodes wait for this healthcheck before starting

  pg-node1:
    build:
      context: ./patroni     # Uses patroni/Dockerfile
    environment:
      - NODE_NAME=pg-node1   # Used in entrypoint.sh to configure patroni.yml
      - NODE_HOST=pg-node1   # Used for connect_address in patroni.yml
      - POSTGRES_PASSWORD    # Read from .env file
      - REPLICATION_PASSWORD # Read from .env file
    ports:
      - "7432:5432"          # PostgreSQL accessible on Mac at localhost:7432
      - "8081:8008"          # Patroni REST API at localhost:8081
    depends_on:
      etcd:
        condition: service_healthy  # Only starts after etcd is ready
```

---

### etcd/Dockerfile
Builds etcd from Alpine Linux. Works on both Intel and Apple Silicon Macs.
```dockerfile
FROM alpine:latest

RUN apk add --no-cache curl bash

# Detect CPU architecture (amd64 for Intel, arm64 for Apple Silicon)
RUN ARCH=$(uname -m) && \
    if [ "$ARCH" = "aarch64" ]; then ARCH="arm64"; else ARCH="amd64"; fi && \
    curl -L https://github.com/etcd-io/etcd/releases/download/v3.5.9/etcd-v3.5.9-linux-${ARCH}.tar.gz \
    | tar xzf - && \
    mv etcd-v3.5.9-linux-${ARCH}/etcd /usr/local/bin/ && \
    mv etcd-v3.5.9-linux-${ARCH}/etcdctl /usr/local/bin/ && \
    rm -rf etcd-v3.5.9-linux-${ARCH}

EXPOSE 2379 2380

CMD ["etcd"]
```

**Why Alpine?** Smallest possible base image (~5MB). etcd is a single binary so no other dependencies needed.

**Why build from source instead of using bitnami/etcd?** The bitnami image is not available on Docker Hub for all architectures. Building ourselves ensures it works on both Intel and Apple Silicon Macs.

---

### haproxy/haproxy.cfg
Load balancer configuration. Routes writes to primary, reads to replicas.
```
global
    log stdout format raw local0
    maxconn 4096
    # maxconn: maximum total connections HAProxy accepts

defaults
    log     global
    mode    tcp
    # mode tcp: forward raw bytes without parsing
    # PostgreSQL uses binary protocol, not HTTP
    # If mode http is used, HAProxy breaks PostgreSQL connections
    option  tcplog
    timeout connect 5s    # How long to wait when connecting to backend
    timeout client  30s   # How long idle client connection stays open
    timeout server  30s   # How long idle server connection stays open
    retries 3             # Retry failed connections 3 times

# WRITE PORT - only primary accepts writes
frontend pg_write
    bind *:5000
    default_backend pg_primary

backend pg_primary
    option httpchk GET /primary
    # Patroni exposes REST API on port 8008
    # GET /primary returns 200 OK only on the primary node
    # GET /primary returns 503 on replica nodes
    # HAProxy uses this to find who is primary automatically
    default-server inter 3s rise 2 fall 3
    # inter 3s: health check every 3 seconds
    # rise 2: mark UP after 2 consecutive successes
    # fall 3: mark DOWN after 3 consecutive failures
    server pg-node1 pg-node1:5432 check port 8008
    server pg-node2 pg-node2:5432 check port 8008
    server pg-node3 pg-node3:5432 check port 8008

# READ PORT - replicas serve read queries
frontend pg_read
    bind *:5001
    default_backend pg_replicas

backend pg_replicas
    option httpchk GET /replica
    # GET /replica returns 200 OK only on replica nodes
    # Primary returns 503 for /replica
    balance roundrobin
    # roundrobin: distribute reads evenly across replicas
    default-server inter 3s rise 2 fall 3
    server pg-node1 pg-node1:5432 check port 8008
    server pg-node2 pg-node2:5432 check port 8008
    server pg-node3 pg-node3:5432 check port 8008

# STATS PAGE - browser dashboard
frontend stats
    bind *:8404
    mode http
    stats enable
    stats uri /stats
    stats refresh 5s
    # Open http://localhost:8404/stats in browser
    # Green = UP, Red = DOWN
    # In pg_primary: exactly 1 green = healthy
    # In pg_replicas: 2 green = healthy
```

---

### patroni/Dockerfile
Extends PostgreSQL 15 image with Patroni installed.
```dockerfile
FROM postgres:15
# Start from official PostgreSQL 15 image
# This gives us pg_basebackup, pg_rewind, psql etc

RUN apt-get update && apt-get install -y \
    python3 \
    python3-pip \
    python3-psycopg2 \  # Python PostgreSQL driver
    curl \
    && pip3 install patroni[etcd3] --break-system-packages \
    # patroni[etcd3] installs Patroni with etcd3 support
    && apt-get clean

COPY patroni.yml /etc/patroni.yml     # Patroni config (template with placeholders)
COPY entrypoint.sh /entrypoint.sh     # Custom startup script
RUN chmod +x /entrypoint.sh           # Make executable

ENTRYPOINT ["/entrypoint.sh"]
# Overrides the default postgres entrypoint
# Our script fills in config then starts Patroni
# Patroni then manages PostgreSQL lifecycle
```

---

### patroni/entrypoint.sh
Runs on every container start. Fills in config then starts Patroni.
```bash
#!/bin/bash
set -e
# set -e: exit immediately if any command fails

# Replace placeholders in patroni.yml with actual values
# NODE_NAME and NODE_HOST come from docker-compose environment
sed -i "s|__NODE_NAME__|${NODE_NAME}|g" /etc/patroni.yml
sed -i "s|__NODE_HOST__|${NODE_HOST}|g" /etc/patroni.yml

# Replace password placeholders from .env file
sed -i "s|__POSTGRES_PASSWORD__|${POSTGRES_PASSWORD}|g" /etc/patroni.yml
sed -i "s|__REPLICATION_PASSWORD__|${REPLICATION_PASSWORD}|g" /etc/patroni.yml

# Fix data directory permissions
# PostgreSQL refuses to start if data dir is owned by root
# Docker volumes are created as root by default
mkdir -p /var/lib/postgresql/data
chown -R postgres:postgres /var/lib/postgresql/data
chmod 700 /var/lib/postgresql/data
# 700 = owner can read/write/execute, nobody else

echo ">>> Starting Patroni node: ${NODE_NAME}"
exec gosu postgres patroni /etc/patroni.yml
# gosu: switch from root to postgres user
# patroni: start Patroni which manages PostgreSQL
# Patroni reads patroni.yml for all configuration
```

---

### patroni/patroni.yml
Main Patroni configuration. Controls cluster behaviour and PostgreSQL settings.
```yaml
scope: pg-cluster
# Cluster name - ALL nodes must have same scope
# Patroni uses this name in etcd to group nodes

name: __NODE_NAME__
# Replaced by entrypoint.sh with actual node name
# e.g. pg-node1, pg-node2, pg-node3

restapi:
  listen: 0.0.0.0:8008
  connect_address: __NODE_HOST__:8008
  # REST API that HAProxy uses for health checks
  # GET /primary → 200 if this node is primary
  # GET /replica → 200 if this node is replica
  # GET /health  → 200 if PostgreSQL is running

etcd3:
  hosts:
    - etcd:2379
  # Where to find etcd
  # Patroni stores leader lock here
  # Only one node can hold lock → prevents split brain

bootstrap:
  # Settings used when cluster is created for first time
  dcs:
    ttl: 30
    # Leader lock time-to-live in seconds
    # If primary doesn't renew lock every 10s, lock expires after 30s
    # Then another node grabs lock and becomes primary

    loop_wait: 10
    # How often Patroni checks cluster state (seconds)

    retry_timeout: 10
    # How long to wait for etcd operations before giving up

    maximum_lag_on_failover: 1048576
    # 1MB - replica with more lag than this won't be promoted
    # Prevents promoting a very stale replica

    postgresql:
      use_pg_rewind: true
      # After failover, old primary uses pg_rewind to sync
      # pg_rewind finds where timelines diverged and rewinds
      # Then old primary can rejoin as replica automatically

      use_slots: true
      # Use replication slots - ensures WAL kept until replica receives it
      # Prevents replica from falling behind and losing WAL

      parameters:
        # These settings applied to ALL nodes
        wal_level: replica        # Enable WAL streaming replication
        hot_standby: on           # Replicas accept read queries
        max_connections: 200      # Maximum client connections
        max_wal_senders: 10       # One per replica + extras
        max_replication_slots: 10 # One slot per replica
        wal_keep_size: 256        # Keep 256MB of WAL for lagging replicas
        hot_standby_feedback: on  # Replica tells primary about long queries
                                  # Prevents primary vacuuming needed rows

  initdb:
    - encoding: UTF8      # Database character encoding
    - data-checksums      # Detect data corruption on disk

  pg_hba:
    # Authentication rules (pg_hba.conf)
    - host replication replicator 0.0.0.0/0 md5
      # Allow replicator user to connect for WAL streaming from anywhere
    - host all all 0.0.0.0/0 md5
      # Allow all users from anywhere with password

  users:
    # Created automatically on cluster initialization
    admin:
      password: __POSTGRES_PASSWORD__
      options:
        - createrole    # Can create other roles
        - createdb      # Can create databases
    replicator:
      password: __REPLICATION_PASSWORD__
      options:
        - replication   # Can connect for WAL streaming

postgresql:
  listen: 0.0.0.0:5432
  # Accept connections from any IP
  # Needed so replicas and HAProxy can connect

  connect_address: __NODE_HOST__:5432
  # How other nodes reach this PostgreSQL
  # Replaced by entrypoint.sh with actual hostname

  data_dir: /var/lib/postgresql/data
  # Where PostgreSQL stores data
  # Mounted as Docker volume for persistence

  bin_dir: /usr/lib/postgresql/15/bin
  # Where PostgreSQL binaries are (pg_ctl, pg_rewind etc)

  pgpass: /tmp/pgpass
  # Password file for pg_rewind operations

  authentication:
    replication:
      username: replicator
      password: __REPLICATION_PASSWORD__
      # Credentials for streaming replication connections
    superuser:
      username: admin
      password: __POSTGRES_PASSWORD__
      # Patroni uses this to manage PostgreSQL
    rewind:
      username: admin
      password: __POSTGRES_PASSWORD__
      # Used by pg_rewind when rejoining after failover

  parameters:
    unix_socket_directories: '/var/run/postgresql'
    # Where Unix socket is created inside container

tags:
  nofailover: false
  # false = this node CAN be promoted to primary
  # true = this node will never be promoted (useful for DR replicas)

  noloadbalance: false
  # false = HAProxy includes this node in read pool
  # true = exclude from read load balancing

  clonefrom: false
  # true = other nodes prefer to clone from this node
  # Useful for nodes with fast disks

  nosync: false
  # false = normal async replication
  # true = exclude from synchronous replication
```

---

## Testing the Cluster

### Check replication status
```bash
docker exec -it pg-node2 psql -U admin -d postgres \
  -c "SELECT application_name, state,
      (sent_lsn - replay_lsn) AS lag_bytes
      FROM pg_stat_replication;"
```

### Check if node is primary or replica
```bash
# Returns f=primary, t=replica
docker exec -it pg-node1 psql -U admin -d postgres \
  -c "SELECT pg_is_in_recovery();"
```

### Write data and verify replication
```bash
docker exec -it pg-node2 psql -U admin -d postgres \
  -c "CREATE TABLE test(id serial, msg text);
      INSERT INTO test(msg) VALUES ('hello from primary');"

docker exec -it pg-node1 psql -U admin -d postgres \
  -c "SELECT * FROM test;"
```

### Simulate automatic failover
```bash
docker stop pg-node2          # Kill primary
sleep 25                      # Wait for Patroni to elect new leader
docker exec -it pg-node1 patronictl -c /etc/patroni.yml list
docker start pg-node2         # Bring back - auto rejoins as replica
```

---

## Monitoring

| URL | What you see |
|---|---|
| http://localhost:8404/stats | HAProxy dashboard |
| http://localhost:8081 | pg-node1 Patroni status |
| http://localhost:8082 | pg-node2 Patroni status |
| http://localhost:8083 | pg-node3 Patroni status |

### Connect with pgAdmin
- Host: `localhost`
- Port: `7432` (node1), `7433` (node2), `7434` (node3)
- Username: `admin`
- Password: value from your `.env` file

---

## Common Interview Questions

**Q: What is WAL and why is it important for replication?**
WAL (Write Ahead Log) is PostgreSQL's transaction log. Every change is written here before applying to data files. Replicas stream this log and replay it to stay in sync.

**Q: What is split brain and how does Patroni prevent it?**
Split brain is when two nodes both think they are primary — leads to data corruption. Patroni uses etcd as a distributed lock. Only one node can hold the leader lock at a time, making split brain impossible.

**Q: How fast is Patroni failover?**
10-30 seconds. Controlled by `ttl` (30s) and `loop_wait` (10s) settings.

**Q: What happens to the old primary after failover?**
Patroni uses `pg_rewind` to find where the old primary's data diverges from the new primary, rewinds it to that point, then lets it replay WAL from the new primary. It automatically rejoins as a replica.

**Q: How does HAProxy know which node is primary?**
Patroni exposes a REST API on port 8008. The `/primary` endpoint returns HTTP 200 only on the primary, 503 on replicas. HAProxy polls this every 3 seconds and routes writes only to the node returning 200.
