# FleetPilot — backup and restore runbook

All commands run in PowerShell with `$env:AWS_PROFILE="iap-dev"`, region `ca-central-1`.

## What is protected, and how

| Data | Where | Protection | Can be rebuilt? |
|---|---|---|---|
| Accounts, vehicles, devices, logins (USER#), alert rules, geofences, alerts | DynamoDB `iap-dev-fleet` | Point-in-time recovery (any second, last 35 days) + deletion protection | No — this is the one to restore |
| Raw tracker data (source of truth) | S3 `iap-dev-lake-…/raw/mp91/` | Bucket versioning (deleted/overwritten objects are kept as old versions) | No — restore old versions |
| Silver / gold (trips, dashboards) | S3 `silver/`, `gold/` | Versioning | Yes — rebuilt from raw by the processor |
| Unsent tracker data on the edge server | `/var/spool/iap-edge` (EBS) | fsync before ack; replayed on restart; survives reboot/recover | Tracker resends anything not acknowledged |
| Logins (passwords) | Cognito user pool | Not exportable by AWS design | Users re-invited if the pool is lost (USER# links survive in DynamoDB) |
| Infrastructure | Terraform in git | Code | `terraform apply` |

## Restore 1 — DynamoDB (bad data, accidental delete)

PITR restores into a NEW table; nothing is overwritten.

```powershell
# 1. Pick the moment just before the problem (UTC)
aws dynamodb restore-table-to-point-in-time --source-table-name iap-dev-fleet `
  --target-table-name iap-dev-fleet-restore --restore-date-time 2026-11-27T15:00:00Z

# 2. Wait until ACTIVE (a few minutes for a small table)
aws dynamodb describe-table --table-name iap-dev-fleet-restore --query Table.TableStatus

# 3. Inspect what you got back
aws dynamodb scan --table-name iap-dev-fleet-restore --max-items 20
```

Then either:
- **Copy back only what was lost** (preferred): `get-item` from the restore table, `put-item` into `iap-dev-fleet` for the affected keys; or
- **Whole-table rollback**: point both Lambdas at the restored table (Lambda env `FLEET_TABLE`, plus the IAM policy resources), verify, then plan a proper migration. This drifts from Terraform — only in an emergency.

Delete `iap-dev-fleet-restore` when done (it costs storage while it exists).

## Restore 2 — S3 raw data (file deleted or overwritten)

```powershell
# list versions of a key (or a prefix)
aws s3api list-object-versions --bucket iap-dev-lake-313092058964 --prefix raw/mp91/year=2026/month=11/day=27/
# a deleted object has a "DeleteMarker": remove the marker to bring the file back
aws s3api delete-object --bucket iap-dev-lake-313092058964 --key <key> --version-id <delete-marker-version-id>
```

## Restore 3 — rebuild trips and dashboards

Silver/gold are derived. After restoring raw files (or if gold looks wrong):

```powershell
python scripts\fleet_admin.py refresh                         # rebuild every account's gold now
aws lambda invoke --function-name iap-dev-mp91-process --payload '{\"backlog\": true, \"force\": true}' --cli-binary-format raw-in-base64-out out.json   # also re-sweep 7 days of raw
```

## Restore test (do once per quarter; record the date here)

1. Restore DynamoDB to 10 minutes ago into `iap-dev-fleet-restore` (Restore 1, steps 1–3).
2. Check it contains `ACCOUNT#ajith / META`, the vehicles and `USER#…` items.
3. Delete the restore table.

| Date | Who | Result |
|---|---|---|
|  |  |  |
