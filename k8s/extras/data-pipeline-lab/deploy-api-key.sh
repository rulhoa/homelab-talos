#!/usr/bin/env bash
# Creates (or updates) the dd-api-key Secret that Airflow's OpenLineage transport needs.
# The key is read from a git-ignored .env file next to this script and never printed:
#
#   dd-api-key=<your Datadog API key>
#
# Usage: ./deploy-api-key.sh [env-file]      (run after applying data-pipeline-lab.yaml;
#        Airflow waits in CreateContainerConfigError until the secret exists)
set -euo pipefail

NAMESPACE="${NAMESPACE:-data-pipeline-lab}"
ENV_FILE="${1:-$(dirname "$0")/.env}"

[[ -f "$ENV_FILE" ]] || { echo "error: $ENV_FILE not found (expected a line: dd-api-key=<key>)" >&2; exit 1; }

KEY="$(sed -n 's/^dd-api-key=//p' "$ENV_FILE" | head -n1 | tr -d '\r\n"'"'")"
[[ -n "$KEY" ]] || { echo "error: no 'dd-api-key=' line with a value in $ENV_FILE" >&2; exit 1; }

kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 \
  || { echo "error: namespace $NAMESPACE does not exist; apply data-pipeline-lab.yaml first" >&2; exit 1; }

# client-side dry run + apply: works whether or not the secret already exists
kubectl -n "$NAMESPACE" create secret generic dd-api-key \
  --from-literal=api-key="$KEY" --dry-run=client -o yaml \
  | kubectl apply -f - >/dev/null

echo "secret/dd-api-key applied in namespace $NAMESPACE"
