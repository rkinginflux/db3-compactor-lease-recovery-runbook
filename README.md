# DB3 Compactor Lease Object Recovery Runbook

This repo contains a script to find and delete broken lease objects in S3-compatible storage (SeaweedFS S3 in our case) for InfluxDB 3 Enterprise.

It targets the failure mode where:
- `head-object` succeeds for a lease key, but
- reading object body fails (incomplete read / chunk missing), causing compactor lease acquisition loops.

## Script

- `scripts/fix-broken-lease-objects.sh`

## What it does

1. Reads S3 credentials from a Kubernetes secret.
2. Lists lease-like keys under a prefix.
3. Attempts to read each lease object body.
4. Deletes only keys that are not readable.
5. Verifies whether the key is recreated/readable.
6. Prints compactor + filer log counters for quick health check.

## Requirements

- `kubectl`
- `aws` CLI
- Access to the cluster and the object-store secret

## Example

```bash
chmod +x scripts/fix-broken-lease-objects.sh

KUBECONFIG=/home/$USER/.kube/admin.conf \
./scripts/fix-broken-lease-objects.sh \
  --endpoint http://192.168.0.19:8333 \
  --bucket lab \
  --prefix idaho/ \
  --secret-namespace influxdb3 \
  --secret-name db3-influxdb3-enterprise-object-storage
```

## Dry run

```bash
KUBECONFIG=/home/$USER/.kube/admin.conf \
./scripts/fix-broken-lease-objects.sh --dry-run
```

## Notes

- This script intentionally deletes only unreadable `*lease*` keys.
- For severe storage corruption, follow up with SeaweedFS integrity checks.
