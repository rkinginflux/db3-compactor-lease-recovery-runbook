#!/usr/bin/env bash
set -euo pipefail

ENDPOINT="http://192.168.0.19:8333"
BUCKET="lab"
PREFIX="idaho/"
SECRET_NAMESPACE="influxdb3"
SECRET_NAME="db3-influxdb3-enterprise-object-storage"
COMPACTOR_NAMESPACE="influxdb3"
COMPACTOR_POD="db3-influxdb3-enterprise-compactor-0"
FILER_NAMESPACE="s3"
FILER_POD="seaweedfs-filer-0"
DRY_RUN="false"

usage() {
  cat <<'EOF'
Usage: fix-broken-lease-objects.sh [options]

Options:
  --endpoint URL                S3 endpoint (default: http://192.168.0.19:8333)
  --bucket NAME                 Bucket name (default: lab)
  --prefix PREFIX               Object prefix to scan (default: idaho/)
  --secret-namespace NS         Namespace with object-store secret (default: influxdb3)
  --secret-name NAME            Secret name with access-key-id/secret-access-key
                                (default: db3-influxdb3-enterprise-object-storage)
  --compactor-namespace NS      Compactor namespace (default: influxdb3)
  --compactor-pod NAME          Compactor pod name (default: db3-influxdb3-enterprise-compactor-0)
  --filer-namespace NS          SeaweedFS filer namespace (default: s3)
  --filer-pod NAME              SeaweedFS filer pod name (default: seaweedfs-filer-0)
  --dry-run                     Do not delete; only report broken keys
  -h, --help                    Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --endpoint) ENDPOINT="$2"; shift 2 ;;
    --bucket) BUCKET="$2"; shift 2 ;;
    --prefix) PREFIX="$2"; shift 2 ;;
    --secret-namespace) SECRET_NAMESPACE="$2"; shift 2 ;;
    --secret-name) SECRET_NAME="$2"; shift 2 ;;
    --compactor-namespace) COMPACTOR_NAMESPACE="$2"; shift 2 ;;
    --compactor-pod) COMPACTOR_POD="$2"; shift 2 ;;
    --filer-namespace) FILER_NAMESPACE="$2"; shift 2 ;;
    --filer-pod) FILER_POD="$2"; shift 2 ;;
    --dry-run) DRY_RUN="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1"; usage; exit 1 ;;
  esac
done

if ! command -v kubectl >/dev/null 2>&1; then
  echo "ERROR: kubectl not found"
  exit 1
fi
if ! command -v aws >/dev/null 2>&1; then
  echo "ERROR: aws CLI not found"
  exit 1
fi

echo "[1/6] Fetching credentials from secret ${SECRET_NAMESPACE}/${SECRET_NAME}"
AK="$(kubectl -n "$SECRET_NAMESPACE" get secret "$SECRET_NAME" -o jsonpath='{.data.access-key-id}' | base64 -d)"
SK="$(kubectl -n "$SECRET_NAMESPACE" get secret "$SECRET_NAME" -o jsonpath='{.data.secret-access-key}' | base64 -d)"
if [[ -z "$AK" || -z "$SK" ]]; then
  echo "ERROR: could not read access-key-id / secret-access-key from secret"
  exit 1
fi

export AWS_ACCESS_KEY_ID="$AK"
export AWS_SECRET_ACCESS_KEY="$SK"
export AWS_DEFAULT_REGION="us-east-1"

TMP_KEYS="$(mktemp)"
TMP_BROKEN="$(mktemp)"
trap 'rm -f "$TMP_KEYS" "$TMP_BROKEN"' EXIT

echo "[2/6] Listing lease-like keys in s3://${BUCKET}/${PREFIX}"
aws --endpoint-url "$ENDPOINT" s3api list-objects-v2 \
  --bucket "$BUCKET" \
  --prefix "$PREFIX" \
  --query 'Contents[].Key' \
  --output text \
  | tr '\t' '\n' \
  | grep -i 'lease' \
  | sort -u > "$TMP_KEYS" || true

if [[ ! -s "$TMP_KEYS" ]]; then
  echo "No lease-like keys found under prefix: ${PREFIX}"
  exit 0
fi

cat "$TMP_KEYS"

echo "[3/6] Testing object-body readability"
while IFS= read -r key; do
  [[ -z "$key" ]] && continue
  if aws --endpoint-url "$ENDPOINT" s3 cp "s3://${BUCKET}/${key}" - >/dev/null 2>&1; then
    echo "OK     ${key}"
  else
    echo "BROKEN ${key}"
    echo "$key" >> "$TMP_BROKEN"
  fi
done < "$TMP_KEYS"

if [[ ! -s "$TMP_BROKEN" ]]; then
  echo "No broken lease objects detected."
  exit 0
fi

echo "[4/6] Deleting broken lease objects"
cat "$TMP_BROKEN"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "DRY RUN: skipping delete"
else
  while IFS= read -r key; do
    [[ -z "$key" ]] && continue
    aws --endpoint-url "$ENDPOINT" s3 rm "s3://${BUCKET}/${key}"
  done < "$TMP_BROKEN"
fi

echo "[5/6] Verifying key state after delete"
while IFS= read -r key; do
  [[ -z "$key" ]] && continue
  if aws --endpoint-url "$ENDPOINT" s3api head-object --bucket "$BUCKET" --key "$key" >/dev/null 2>&1; then
    if aws --endpoint-url "$ENDPOINT" s3 cp "s3://${BUCKET}/${key}" - >/dev/null 2>&1; then
      echo "RECOVERED ${key} (present + readable)"
    else
      echo "PRESENT_BUT_UNREADABLE ${key}"
    fi
  else
    echo "MISSING ${key}"
  fi
done < "$TMP_BROKEN"

echo "[6/6] Quick health counters"
echo "Compactor lease acquisition failures (last 2m):"
kubectl -n "$COMPACTOR_NAMESPACE" logs "$COMPACTOR_POD" --since=2m | grep -c 'lease acquisition failed with error' || true

echo "Compactor request/response body errors (last 2m):"
kubectl -n "$COMPACTOR_NAMESPACE" logs "$COMPACTOR_POD" --since=2m | grep -c 'request or response body error' || true

echo "Filer primary_lease stream failures (last 2m):"
kubectl -n "$FILER_NAMESPACE" logs "$FILER_POD" --since=2m | grep -c 'GetObjectHandler: failed to stream .*primary_lease' || true

echo "Done."
