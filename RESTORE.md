# Disaster recovery — restoring qcguy on a fresh host

Use this **only** when rebuilding qcguy on a brand-new host, or after the data disk
(`/dev/sdb1` → `/mnt/minikube-backups`) is wiped or lost. A normal redeploy on the
existing host needs none of this: MySQL's datadir persists on the `/mnt/qcguy-mysql`
hostPath and Ghost comes straight back with its content (verified by a live cluster
restart — see `docs/superpowers/specs/2026-06-30-sqlite-to-mysql-migration-design.md`).

The **infrastructure** (manifests + secrets) reproduces from `main`; the **data does
not** — it is never in git. This runbook restores the data.

## What is backed up, and where

Node path `/mnt` is a Docker bind to host `/mnt/minikube-backups/minikube-mnt`.

| Artifact | Location | In weekly + GCS backup? |
|---|---|---|
| MySQL **raw datadir** | `/mnt/qcguy-mysql/` | ✅ |
| MySQL **logical dumps** | `/mnt/qcguy-mysql-backups/qcguy-MM-DD-YY.sql.gz` | ✅ |
| Ghost **content** (images/themes) | `/mnt/qcguy-ghost/` (the content PVC) | ✅ |
| Vault secret (mysql config + creds) | `vault/ghost.secret.sops.env` (this repo) | ✅ repo is backed up; deploy pushes it to Vault |

Weekly archive — STEP0 `backup-minikube-mnt.sh`, Mondays ~05:00 Europe/London:
- Local: `/mnt/minikube-backups/private-cloud-MM-DD-YY.tgz`
- Off-site: `gs://private_cloud_backup/private-cloud-MM-DD-YY.tgz` (Coldline, GCP project `igtrader-296013`)

## Restore procedure

### 0. Obtain an archive (skip if the data disk survived)
```sh
GCLOUD=/home/cloud/google-cloud-sdk/bin/gcloud
"$GCLOUD" auth activate-service-account --key-file=/home/cloud/.gcp/step0-backup-key.json
"$GCLOUD" storage ls gs://private_cloud_backup/                 # pick the newest private-cloud-*.tgz
"$GCLOUD" storage cp gs://private_cloud_backup/private-cloud-<date>.tgz /tmp/
```

### 1. Restore qcguy's data dirs (in place)
The archive stores paths without the leading `/`. Extract just qcguy's dirs so you don't
clobber the other apps in the archive:
```sh
sudo tar xzf /tmp/private-cloud-<date>.tgz -C / \
  mnt/minikube-backups/minikube-mnt/qcguy-mysql \
  mnt/minikube-backups/minikube-mnt/qcguy-mysql-backups \
  mnt/minikube-backups/minikube-mnt/qcguy-ghost
ls /mnt/minikube-backups/minikube-mnt/qcguy-mysql       # InnoDB files present
```

### 2. Bring up the cluster and deploy qcguy
Start the cluster (STEP0 `start-scratch.sh`; `cluster-autostart.sh` reconciles health),
then trigger the qcguy Jenkins job — it runs `vaultSync` (writes the mysql config + creds
to `kv/qcguy/ghost`) then `kubectl apply -f compiled.yaml`:
```sh
curl -X POST 'https://<user:token>@jenkins.traderyolo.com/job/qcguy/build?token=qcguy'   # see STEP0/start-scratch.sh
```
The MySQL StatefulSet binds its hostPath PV to the restored `/mnt/qcguy-mysql` datadir, so
Ghost comes up **with the restored content** (this is the default, "Path A — raw datadir").
Verify:
```sh
kubectl -n qcguy get pods
curl -s -o /dev/null -w "%{http_code}\n" -H "X-Forwarded-Proto: https" https://www.qcguy.com/
```

### 3. Recovery path — restore from the logical dump
A raw-datadir tar of a *running* MySQL is not guaranteed crash-consistent. If MySQL won't
start cleanly, or you deployed onto an empty datadir, restore the last weekly logical dump
(crash-consistent, always restorable). Ghost must not write during the restore:
```sh
kubectl -n qcguy scale deployment/qcguy --replicas=0

# clean target (Ghost may have already created an empty schema on first boot)
kubectl -n qcguy exec mysql-0 -c mysql -- sh -c \
  'mysql -u root -p"$(cat /vault/secrets/mysql-root)" -e "DROP DATABASE IF EXISTS ghost; CREATE DATABASE ghost CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci; GRANT ALL ON ghost.* TO \"ghost\"@\"%\"; FLUSH PRIVILEGES;"'

# load the dump (it was made with --databases ghost, so it targets the ghost DB)
zcat /mnt/minikube-backups/minikube-mnt/qcguy-mysql-backups/qcguy-<date>.sql.gz \
  | kubectl -n qcguy exec -i mysql-0 -c mysql -- sh -c 'mysql -u root -p"$(cat /vault/secrets/mysql-root)"'

kubectl -n qcguy scale deployment/qcguy --replicas=1
```
Restore `/mnt/qcguy-ghost` (step 1) for the content files if it wasn't already.

### 4. Last resort — the legacy pre-MySQL SQLite backup
The one-time pre-migration snapshot is at `~/qcguy-migration-backup/<date>/ghost.db`
(+ `content.tgz`) on the operator's machine. **It is NOT in the weekly/off-site backup and
predates every post-migration change** — use only if all MySQL backups are gone. Reload it
into MySQL with the one-off Job `k8s/mysql-migration-job.yaml`
(`sqlite3-to-mysql --without-foreign-keys`); see
`docs/superpowers/plans/2026-06-30-sqlite-to-mysql-migration.md`.

## Verify after restore
- `kubectl top pod -n qcguy` — Ghost CPU idle; logs show **no** `getTime is not a function`.
- Row counts of `posts` / `members` / `emails` match the dump or last-known values.
- The 16 long-text columns are `longtext`, not `text` (see Notes). Check with
  `SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='ghost' AND data_type='longtext';`
  (expect 16) and re-apply `scripts/widen-longtext.sql` if lower.
- `https://www.qcguy.com/` and `/ghost/` return 200; spot-check a known post and member.

## Notes

- **MySQL is 8.4 LTS and the ghost tables are `utf8mb4_0900_ai_ci` (since 2026-11-14).**
  Upgraded from 8.0.46 in place (data-dictionary 80023 -> 80300), so a raw datadir from
  before that date is an 8.0 datadir: 8.4 will upgrade it again on start, but an 8.4
  datadir can NOT be opened by 8.0. The tables were converted from the legacy
  `utf8mb4_general_ci` because Ghost 6.77 creates new tables without a COLLATE and they
  failed their foreign keys to `members.id`; a logical dump restored into a fresh MySQL 8.4
  keeps 0900_ai_ci. `--mysql-native-password=ON` is required (all accounts use native auth).
  Pre-upgrade copies: `/mnt/minikube-backups/qcguy-pre-upgrade-20261114-0905/`.
- **Empty-MySQL first boot is a valid state** (verified): Ghost 6.47.0 runs its 301
  migrations, builds the full schema, seeds defaults, and serves a **blank** site. That is
  the "no backup, start clean" outcome — not an error.
- The restore relies on the MySQL password in `vault/ghost.secret.sops.env` (committed). It
  matches the recreated `ghost` user and a raw-datadir restore **unless the password was
  rotated after the backup** — in that case prefer the logical-dump path (step 3), which
  re-creates the user/grant against the current Vault password.
- **Manual schema change: `email_batches.error_data` is widened to LONGTEXT** (applied
  2026-09-06, not tracked by Ghost migrations). Ghost stores the full newsletter HTML plus
  recipient list in that column when a send fails; with the stock `TEXT` (64 KB) type the
  write fails with `Data too long for column 'error_data'`, the email/batch rows stay stuck
  in `submitting`, and Ghost Admin shows the post as "sent" with no Retry button (this hid
  a Mailgun 429 daily-limit failure on 2026-09-01). A raw-datadir restore (step 1) keeps the
  change; a logical-dump restore made after 2026-09-06 keeps it too; a **clean/empty-MySQL
  boot or any older dump does not**. Re-apply with:
  ```sql
  ALTER TABLE email_batches MODIFY error_data LONGTEXT NULL;
  ```
- **Manual schema change: 15 more columns widened to LONGTEXT** (applied 2026-12-08, script
  `scripts/widen-longtext.sql`). Ghost's `schema.js` marks them `fieldtype: 'long'`, but this
  DB had them as `TEXT` (64 KB),
  already so in the pre-8.4-upgrade dump, so not caused by that upgrade. The first article over 64 KB of Lexical JSON failed on every save/publish with a
  500 `Data too long for column 'lexical'` on `post_revisions` (post `6b16b128...`,
  2026-12-07/08). Covers `posts.{mobiledoc,lexical,html,plaintext}`,
  `post_revisions.lexical`, `mobiledoc_revisions.mobiledoc`,
  `emails.{error_data,html,plaintext,source}`, `snippets.{mobiledoc,lexical}`,
  `comments.html`, `automation_action_revisions.email_lexical`,
  `welcome_email_automated_emails.lexical`. Same restore caveat as above: dumps from before
  2026-12-08 need the script re-applied.
- Keep the Ghost image pinned to the version that produced the backup (`ghost:6.47.0` in
  `compiled.yaml`); a newer image could attempt migrations against restored data.
