#!/bin/bash
set -e

sed -i "s|__NODE_NAME__|${NODE_NAME}|g" /etc/patroni.yml
sed -i "s|__NODE_HOST__|${NODE_HOST}|g" /etc/patroni.yml

echo ">>> Fixing data directory permissions..."
mkdir -p /var/lib/postgresql/data
chown -R postgres:postgres /var/lib/postgresql/data
chmod 700 /var/lib/postgresql/data

echo ">>> Starting Patroni node: ${NODE_NAME}"
exec gosu postgres patroni /etc/patroni.yml