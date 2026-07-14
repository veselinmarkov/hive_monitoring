#!/bin/bash
# Initialises the in-cluster MySQL database from the sql_init/ folder.
#
# Run this once after the MySQL pod is Ready and before the backend pods start
# (or with the backend scaled to 0 to avoid connection errors during import).
#
# Usage (from the repo root):
#   bash eks/k8s/init-db.sh
#
# Prerequisites:
#   - kubectl configured for hive-cluster
#   - sql_init/ folder present in the current directory

set -euo pipefail

NAMESPACE="hive"
SQL_DIR="sql_init"

if [ ! -d "$SQL_DIR" ]; then
  echo "ERROR: $SQL_DIR directory not found. Run this script from the repo root."
  exit 1
fi

# Wait for the MySQL pod to be Ready
echo "Waiting for MySQL pod to be Ready..."
kubectl wait pod \
  --namespace "$NAMESPACE" \
  --selector app=mysql \
  --for condition=Ready \
  --timeout=120s

POD=$(kubectl get pod -n "$NAMESPACE" -l app=mysql -o jsonpath='{.items[0].metadata.name}')
echo "Using pod: $POD"

# Copy the sql_init folder into the pod
echo "Copying $SQL_DIR/ to pod..."
kubectl cp "$SQL_DIR/" "$NAMESPACE/$POD:/tmp/sql_init"

# Run the imports inside the pod
echo "Running database initialisation..."
kubectl exec -n "$NAMESPACE" "$POD" -- bash -c '
  set -e
  cd /tmp/sql_init

  echo "Creating samples table..."
  mysql -u root -p"$MYSQL_ROOT_PASSWORD" hive < definitions/samples_definition.sql

  echo "Importing hive_wo_samples.dmp.gz..."
  zcat hive_wo_samples.dmp.gz | mysql -u root -p"$MYSQL_ROOT_PASSWORD" hive

  echo "Importing samples_monthly_dump_2024-05.bkp.gz..."
  zcat "samples_monthly_dump_2024-05.bkp.gz" | mysql -u root -p"$MYSQL_ROOT_PASSWORD" hive

  echo "Importing samples_monthly_dump_2024-06.bkp.gz..."
  zcat "samples_monthly_dump_2024-06.bkp.gz" | mysql -u root -p"$MYSQL_ROOT_PASSWORD" hive

  echo "Importing samples_monthly_dump_2024-07.bkp.gz..."
  zcat "samples_monthly_dump_2024-07.bkp.gz" | mysql -u root -p"$MYSQL_ROOT_PASSWORD" hive

  echo "Cleaning up..."
  rm -rf /tmp/sql_init
'

echo ""
echo "Database initialisation complete."
