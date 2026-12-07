# infra

Terraform for the GCP production deployment described in
`docs/dev/thinkingface-design.md` §14 ("GCP production configuration") and
`docs/dev/continuity-design.md` (the Cloud Run / WAL migration). Compose (repo
root `docker-compose.yml`) and this differ only in environment variables and
the storage driver (`gcs-emulator` locally vs `gcs` here) — that parity is a
deliberate design goal.

## What this provisions

- `google_storage_bucket.main` — the single bucket holding `lfs/` and
  `blobs/` (both content-addressed and immutable — `lfs/` for LFS objects,
  `blobs/` for every other file the sync worker publishes off a pushed ref;
  no per-repository, human-readable layout exists in the bucket itself, only
  in the destination side of the `gcloud storage cp` script
  `GET /api/v1/repos/{kind}/{ns}/{name}/gcs/{rev}` generates), and `wal/` (the
  git write-ahead log — primary persistence for git data, see
  `docs/dev/continuity-design.md` §3; noncurrent versions of
  `wal/**/index.json` are kept indefinitely, since old `index.json`
  generations are the recovery path for the WAL's single point of failure —
  §13/§16, recovery procedure in `docs/dev/wal-index-recovery.md`). Which
  *live* `lfs/`/`blobs/` objects get deleted is reference-counted GC
  (`thinkingface gc`), never a bucket lifecycle rule keyed on object age — but
  because the bucket has versioning enabled, *every* delete this system makes
  only turns an object noncurrent, so lifecycle rules have to prune those
  noncurrent versions for the deletes to actually free storage. Two do it by
  noncurrent age: `var.lfs_blobs_noncurrent_retention_days` (default 30 days,
  `lfs/`/`blobs/`, what `thinkingface gc` deletes) and
  `var.wal_pack_noncurrent_retention_days` (default 30 days, `wal/**/*.pack`,
  the packs WAL compaction supersedes — matched by suffix precisely so
  `index.json` generations stay untouched). `tmp/uploads/` is covered by its
  own `var.tmp_uploads_retention_days` rule (default 1 day), which sets no
  `with_state` and therefore matches live *and* archived objects: the same
  window collects both the orphan of a failed upload and the noncurrent
  staging copy the promote handler's delete leaves behind. Versioning and soft
  delete otherwise stay purely as a safety net against operator error. The bucket
  also carries `lifecycle { prevent_destroy = true }`, so tearing it down on
  purpose means removing that block first. It also carries a `cors` block —
  see "Browser access to GCS needs bucket CORS" below
- `google_artifact_registry_repository.images` — Docker repo for
  backend/frontend images
- `google_sql_database_instance.main` — Cloud SQL for PostgreSQL 17, private
  IP only (via `google_service_networking_connection`) and `ssl_mode =
  "ENCRYPTED_ONLY"`, so the session — including the password sent during the
  connect handshake — is encrypted rather than merely off the internet; the
  `DATABASE_URL` secret is built with `sslmode=require` to match. Deletion is
  guarded three ways (provider `deletion_protection`, GCP-side
  `settings.deletion_protection_enabled` so `gcloud sql instances delete`
  fails too, and `lifecycle { prevent_destroy = true }` so no plan reaches the
  delete — including the one that setting `database_backend = "sqlite"` would
  produce). Automated daily backups + PITR. Holds metadata only (repos / ACL / LFS ledger / jobs /
  experiments) — it is never on the git consistency path
  (`docs/dev/continuity-design.md` §1, §5 invariant 6)
- `google_service_account.api` — the api workload identity, scoped to:
  - `roles/storage.objectAdmin` on the bucket only (not project-wide)
  - `roles/iam.serviceAccountTokenCreator` on itself (keyless `signBlob` for
    LFS signed URLs)
  - `roles/cloudsql.client`
  - `roles/secretmanager.secretAccessor` on each of the three secrets below
- `google_cloud_run_v2_service.api` — the Go backend (HF-compatible REST +
  git smart HTTP + LFS batch + Parquet viewer), gen2 execution environment,
  h2c end-to-end, `min_instance_count = 1`, CPU always-allocated, Direct VPC
  egress to reach Cloud SQL's private IP. See "Cloud Run settings" below for
  the reasoning behind each setting
- `google_cloud_run_v2_job.compact` — runs `thinkingface compact` (WAL
  compaction, `docs/dev/continuity-design.md` §10), same image/SA/VPC egress/
  secrets as `api`
- `google_service_account.compact_scheduler` +
  `google_cloud_run_v2_job_iam_member.compact_scheduler_invoker` +
  `google_cloud_scheduler_job.compact` — triggers the compact Job once a day
  via the Cloud Run Admin API's `jobs.run` method (OAuth token, scoped SA
  that can only invoke this one job)
- `google_cloud_run_v2_job.gc` — runs `thinkingface gc` (reference-counted GC
  of `lfs/`/`blobs/`), same image/SA/VPC egress/secrets as `api`/`compact`,
  but its own timeout and schedule (see "Cloud Run Job settings"
  below). **Reports only by default** — see "Reference-counted GC" below for
  how to turn on actual deletion
- `google_service_account.gc_scheduler` +
  `google_cloud_run_v2_job_iam_member.gc_scheduler_invoker` +
  `google_cloud_scheduler_job.gc` — triggers the gc Job once a week (offset
  from `compact`'s schedule so the two never run at once), same pattern as
  the compact scheduler resources above
- `google_cloud_run_v2_service.web` — stateless Cloud Run service for the
  Next.js frontend (deployed with a placeholder image on first apply; CI
  owns the image afterwards, see `lifecycle.ignore_changes`)
- Three Secret Manager secrets: the assembled `DATABASE_URL`, the seeded
  admin password, and the session secret — none of these are ever written
  to a `.tf` state-adjacent file in plaintext outside Secret Manager itself
  (`terraform.tfstate` will contain them, though — treat state as
  sensitive, e.g. a GCS backend with encryption + restricted IAM)

Not provisioned here: a custom domain / TLS front for `api` and `web`. Cloud
Run terminates TLS itself and serves each service on its own `*.run.app`
URL, which is enough to get started; add a
`google_cloud_run_domain_mapping` (or an External HTTPS LB + Cloud Armor/IAP
in front of both services, per the old §14 diagram) once you've decided on a
domain strategy for your environment.

## Browser access to GCS needs bucket CORS

Two Web UI features fetch object bytes straight from the browser instead of through a plain
download link: the dataset viewer's SQL mode (DuckDB-WASM downloads the whole Parquet file to
query it client-side) and the tabular file preview's full-text fallback for CSV/JSON Lines
files over 512 KB. Both go through `api`'s resolve handler
(`backend/internal/api/resolve.go`), which — once `SupportsSignedURL()` is true, i.e.
`STORAGE_DRIVER=gcs` as this Terraform always configures — answers with a `302` to a
short-lived signed URL on `storage.googleapis.com` rather than streaming the bytes itself.
That's a third origin (neither `api`'s nor `web`'s), so the browser's CORS check runs against
the *bucket*, not against `api`, and `TF_ALLOWED_ORIGINS` (which only governs `api`'s own CORS
responses) does nothing for it.

`google_storage_bucket.main` therefore carries its own `cors` block, allowing `GET`/`HEAD` from
`local.web_origin` — the exact same value `TF_ALLOWED_ORIGINS` is built from (`web_public_url`
if set, else `google_cloud_run_v2_service.web.uri`), so the two allow-lists cannot drift apart
by construction. `response_header` exposes `Content-Type`, `Content-Length`, `Content-Range`
and `ETag` (what a Range/ETag-aware reader inspects); `max_age_seconds` is
`var.bucket_cors_max_age_seconds` (default 1 hour). See the resource's own comment in
`main.tf` for the full reasoning, including why a wildcard origin is never the right answer
here (every object behind the bucket becomes reachable through a signed URL the moment a
browser is made to fetch one).

**This bucket CORS policy is half of the fix; the other half is in the frontend and is
already in place.** Both browser fetches above used to be issued with
`credentials: "include"`, and a plain `fetch()` with the default `redirect: "follow"` reuses
that credentials mode across the redirect it follows — so the follow-up request to the signed
GCS URL was credentialed too. GCS never answers with `Access-Control-Allow-Credentials: true`
(there is no such setting to give it), so a browser refused to read the response no matter how
permissive `origin`/`method`/`response_header` were here. They send `credentials: "omit"` now,
which costs nothing because `resolve` performs no permission check — this system has no
private-repository concept (`docs/dev/thinkingface-design.md` §11). Introducing repository
visibility would break that assumption and require the signed URL to be handed back as data
and fetched in a second, uncredentialed request.

Deploying the bucket outside this Terraform? Reproduce the same policy by hand, e.g.:

```bash
cat > cors.json <<'EOF'
[
  {
    "origin": ["https://your-web-origin.example.com"],
    "method": ["GET", "HEAD"],
    "responseHeader": ["Content-Type", "Content-Length", "Content-Range", "ETag"],
    "maxAgeSeconds": 3600
  }
]
EOF
gcloud storage buckets update gs://your-bucket --cors-file=cors.json
```

## Cloud Run settings (api)

| Item | Value | Reason |
|---|---|---|
| Execution environment | gen2 (`EXECUTION_ENVIRONMENT_GEN2`) | Filesystem compatibility for `git`'s fork/exec |
| Container port | `h2c` (named port, container_port 8080) | Avoids HTTP/1's 32 MiB request limit — required for large pushes / LFS batch |
| CPU allocation | Always on (`cpu_idle = false`) | The in-process syncer / webhook workers keep running outside of request handling |
| Resources | 2 vCPU / 8 GiB | `pack-objects` is CPU-hungry and shares the memory budget with the tmpfs cache |
| Concurrency | 40 (`max_instance_request_concurrency`) | The default of 80 is too many for git processes — memory is the limiting factor |
| min/max instances | 1 / `var.api_max_instances` (default 4; always 1 when `database_backend = "sqlite"`) | min=1 keeps the cache warm and avoids cold starts; max is also pinned to 1 for sqlite since Litestream assumes a single writer |
| Request timeout | 3600s | For large clones |
| Health probes | startup + liveness TCP on 8080 (liveness: 30s period, 6 failures ≈ 3 min) | `min_instance_count = 1` with `cpu_idle = false` means nothing ever recycles an instance that has stopped serving. These detect one thing — the listener still accepts — which catches a dead accept loop or a container that never came up, but **not** concurrency saturation (40 stuck `git-upload-pack` children leave the listener perfectly healthy; that would need a saturation metric this config does not have). TCP rather than HTTP because the port is named `h2c`, so Cloud Run runs the service HTTP/2 end-to-end and restricts HTTP probes there — an apply-time constraint `terraform validate` cannot see, whose failure mode is "no revision ever goes ready" or a restart loop. Neither probe touches the database or the bucket: a Cloud SQL blip must not restart the service. `/healthz` remains the container's Dockerfile HEALTHCHECK and the endpoint for an external uptime check |
| `GIT_ROOT` | `/tmp/git` | tmpfs. **A warm cache, not the source of truth** — the source of truth is the WAL in GCS |
| `TF_VIEWER_CACHE_DIR` | `/tmp/cache` | tmpfs. Scratch space for WAL compaction only — the parquet viewer no longer caches to disk (it reads via storage range requests, see `TF_VIEWER_METADATA_CACHE_BYTES`) |

### Why Direct VPC egress (instead of a Serverless VPC Connector / Cloud SQL Auth Proxy sidecar)

- A **Serverless VPC Connector** needs a separate resource (an extra VM-based standing
  component), and its bandwidth cap and cost scale with the number of connector instances.
  Direct VPC egress is entirely a Cloud Run-side setting — no extra resource and no
  throughput ceiling (GA on gen2).
- The **Cloud SQL Auth Proxy sidecar** was used in the GKE StatefulSet, but on Cloud Run it
  would only add complexity for "run a second container permanently just to tunnel port
  5432." Cloud SQL is already private-IP-only (`google_sql_database_instance.main.ip_configuration`),
  so reaching the private IP directly via Direct VPC egress makes the proxy unnecessary.
  The `DATABASE_URL` secret was already assembled by embedding
  `google_sql_database_instance.main.private_ip_address` directly (the GKE version's
  comments assumed the Auth Proxy, but the actual secret-generation code was
  private-IP-direct from the start), so **the secret's format needs no change**.
- `egress = "PRIVATE_RANGES_ONLY"` routes only Cloud SQL-bound traffic (RFC1918) through the
  VPC, while calls to GCS / Secret Manager stay on Cloud Run's normal path (no VPC billing,
  no extra hop).

## Cloud Run Job settings (compact vs gc)

| Item | `compact` | `gc` | Reason for the difference |
|---|---|---|---|
| Resources | 2 vCPU / 8 GiB | 2 vCPU / 8 GiB (same) | `gc` needs the 8 GiB for the same reason `api`/`compact` have it: each pass in `backend/cmd/thinkingface/gc.go` holds an *entire* prefix listing plus the matching reference set in memory at once (`gcBlobs`: all of `blobs/` and every referenced `blob_sha`; `gcLFS`: all of `lfs/` and every `lfs_objects` row) — both scale with total bucket object / row count, not with any one repository. The 2 vCPU is then forced rather than chosen: Cloud Run permits at most 4 GiB per vCPU, so 8 GiB requires ≥ 2 vCPU. `gc` would otherwise be happy with less, since unlike `compact` it never forks `git`/pack-objects and is dominated by sequential GCS List/Delete and Postgres round trips |
| Timeout | 3600s (1h) | 21600s (6h) | `compact` walks one repository's WAL at a time; `gc` does a single unpaginated listing of each of `lfs/`, `blobs/` and `tmp/uploads/lfs/` (`backend/internal/storage.GCS.List` has no page cap) and then deletes orphans one HTTP call at a time (no GCS batch-delete API). A first run against a deployment with a large accumulated backlog needs real headroom; a caught-up bucket finishes in minutes |
| Schedule | daily, 03:00 UTC (`compact_schedule`) | weekly, Sunday 05:00 UTC (`gc_schedule`) | Offset so the two never load Postgres/GCS at the same time. Weekly is enough for `gc` because an orphaned object has no urgency the way an uncompacted WAL does — it just sits there costing storage until the next run |

### Reference-counted GC (`thinkingface gc`)

!!! warning
    **The gc Job exists in `postgres` mode only.** Under
    `database_backend = "sqlite"` it is not created, and `backend/entrypoint.sh`
    refuses `gc` even if a Job is invoked by hand, so a stray
    `gcloud run jobs execute ... --args=gc,--yes` exits 64 without touching the
    bucket. The reason is not just that a non-`serve` subcommand's SQLite writes
    are never replicated back: gc would be reading a Litestream-**restored
    snapshot** while the live `serve` instance owns the only current copy of the
    database. Any LFS object uploaded since that snapshot has no row in the
    Job's copy, so gc would conclude it is unreferenced and delete bytes a
    repository is still serving — and `gcLFSUntracked`, whose entire premise is
    "no `lfs_objects` row means nobody wrote one", would draw that conclusion
    about every one of them. Neither `DeleteOrphanedLFSObject`'s row lock nor
    `DeleteUntrackedLFSObject`'s claim can coordinate across two different
    database files. Reclaiming storage under sqlite has to happen inside the
    serving process, which is separate work.


`thinkingface gc`'s own default is `--dry-run`: it reports orphaned `lfs/`
and `blobs/` objects without deleting anything. The `gc` Job mirrors that —
`var.gc_delete_enabled` (default `false`) controls whether the Job's `args`
include `--yes`:

- **`false` (default)**: the scheduled Job only prints a report (visible via
  `gcloud run jobs executions list` / the execution's logs). Nothing is ever
  deleted by the schedule. This is deliberate — a freshly Terraform-deployed
  environment should not start deleting production storage objects on its
  first scheduled run before an operator has read a few reports and confirmed
  they agree with what the deployment actually still references.
- **`true`**: the scheduled Job passes `--yes` and actually deletes what it
  finds orphaned.

To turn on real deletion once you've reviewed a few dry-run reports:

```bash
terraform apply -var="project_id=my-gcp-project" -var="gc_delete_enabled=true"
```

Or, for a supervised one-off pass without changing the schedule's default:

```bash
gcloud run jobs execute $(terraform output -raw gc_job_name) \
  --args=gc,--yes --region ${REGION}
```

## Database backend: postgres (default) vs sqlite

`var.database_backend` (`"postgres"` | `"sqlite"`) switches how the api
service and the `compact` Job persist metadata:

- **`postgres`** (default): everything described above — Cloud SQL for
  PostgreSQL 17, `DATABASE_URL` assembled from the instance/user/password and
  stored in Secret Manager, `roles/cloudsql.client` + secret-accessor IAM on
  the api SA, `api_max_instances` instances allowed.
- **`sqlite`**: no Cloud SQL instance, database, user, password, or
  `DATABASE_URL` secret are created at all (`count = 0` on each of those
  resources in `main.tf`; the corresponding `terraform output`s become
  `null`). Instead:
  - `DATABASE_URL` is a plain (non-secret) Cloud Run env var:
    `sqlite:///data/db/thinkingface.db` — a path inside the api container's
    ephemeral filesystem, not durable on its own.
  - `TF_LITESTREAM_REPLICA_URL` is set to
    `gs://<bucket>/litestream/thinkingface.db`. `backend/entrypoint.sh`
    (baked into the image, see `backend/Dockerfile`) uses
    [Litestream](https://litestream.io) to restore this file from GCS on
    container start and continuously replicate writes back to it while
    `serve` runs, using the api SA's Application Default Credentials — no
    extra secret or key needed. The bucket IAM binding that already grants
    the api SA `roles/storage.objectAdmin` (for `lfs/`/`blobs/`) covers
    `litestream/` too, since that role isn't prefix-scoped.
  - `scaling.max_instance_count` on `google_cloud_run_v2_service.api` is
    forced to `1` regardless of `var.api_max_instances`: Litestream assumes
    a single writer to the SQLite file, so a second concurrent instance
    would replicate independently and corrupt/diverge the GCS copy.
  - The `compact` Job also restores the file on each run (read-only —
    `compact` never writes SQLite state, see `backend/entrypoint.sh`), but
    is not wrapped in `litestream replicate` since it's a one-shot process,
    not a long-lived server.

**Known limitation**: because `max_instance_count = 1` bounds steady-state
traffic, not an in-flight deploy, a Cloud Run revision rollout can briefly
run the old and new revision side by side (Cloud Run's default rollout
behavior). In `sqlite` mode that means two writers to the same GCS replica
for a short window during every deploy. This is safe for `postgres` mode
(no shared local file) but is a real risk in `sqlite` mode; mitigate by
deploying with `--no-traffic` + a manual `gcloud run services update-traffic`
cutover, or accept the small window if deploys are infrequent.

## Prerequisites

- Terraform 1.15.4 exactly (`required_version` in `versions.tf`, the same as `terraform_version` in `.github/workflows/ci.yml`)
- `gcloud auth application-default login` (or a service account key via
  `GOOGLE_APPLICATION_CREDENTIALS`) with permission to create the resources
  above in the target project
- A GCS bucket for Terraform state (recommended — this repo ships without a
  configured backend; add one before a real apply, see below)

## Usage

```bash
cd infra
terraform init            # add -backend-config=... once you configure a real backend
terraform plan  -var="project_id=my-gcp-project"
terraform apply -var="project_id=my-gcp-project"
```

Or with a `terraform.tfvars`:

```hcl
project_id  = "my-gcp-project"
region      = "asia-northeast1"
environment = "prod"
```

### Remote state

No backend is configured in `versions.tf` (kept blank so `terraform init
-backend=false && terraform validate` works without any GCP project). Before
a real `apply`, add a backend block, e.g.:

```hcl
terraform {
  backend "gcs" {
    bucket = "my-project-terraform-state"
    prefix = "thinkingface"
  }
}
```

## After `apply`

The `web` (Next.js) image needs the api's public URL *at build time* --
`NEXT_PUBLIC_API_URL` is inlined into the browser bundle by `bun run build`
(see `frontend/lib/api.ts` and `frontend/Dockerfile`), unlike every other
setting here which is a plain Cloud Run runtime env var. That forces this
order: deploy `api` (and learn its URL) before you build `web`.

1. Build and push the backend image to the Artifact Registry repo
   (`terraform output artifact_registry_repository`):
   ```bash
   gcloud auth configure-docker ${REGION}-docker.pkg.dev
   docker build -t ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/backend:latest ../backend
   docker push ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/backend:latest
   ```
2. Point Cloud Run's `api` service and the `compact`/`gc` Jobs at the real
   backend image (Terraform deliberately ignores drift on that field after
   the first apply for all three resources):
   ```bash
   gcloud run deploy $(terraform output -raw api_service_name) \
     --image ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/backend:latest \
     --region ${REGION}

   gcloud run jobs update $(terraform output -raw compact_job_name) \
     --image ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/backend:latest \
     --region ${REGION}

   gcloud run jobs update $(terraform output -raw gc_job_name) \
     --image ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/backend:latest \
     --region ${REGION}
   ```
3. Decide where `api` is actually reachable: either its Cloud Run-assigned
   `*.run.app` URL (`terraform output -raw api_url`), or a custom domain once
   you've wired up a domain mapping / LB in front of it. Set `TF_PUBLIC_URL`
   (`api_public_url` var, defaults to a placeholder
   `https://api.{environment}.example.com`) to that value and re-apply --
   this also updates `api`'s CORS allow-list for the `web` origin (see
   `web_public_url` below) and its LFS / HF-compatible resolve redirects,
   both of which otherwise still point at the placeholder:
   ```bash
   terraform apply -var="project_id=${PROJECT}" \
     -var="api_public_url=$(terraform output -raw api_url)"
   ```
4. Build and push the frontend image, baking in `api`'s now-final public URL
   as a build arg:
   ```bash
   docker build \
     --build-arg NEXT_PUBLIC_API_URL=$(terraform output -raw api_url) \
     -t ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/frontend:latest \
     ../frontend
   docker push ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/frontend:latest
   ```
   Alternatively, build without the build arg: the image then calls the API
   on its own origin and forwards `/api/*` to the `API_URL` env var this
   Terraform already sets on `web` (read at container start,
   `docs/dev/agent-features.md` §1.2). That image needs no rebuild when
   `api`'s URL changes and no CORS entry, at the cost of every browser API
   call taking an extra hop through `web`.
5. Point Cloud Run's `web` service at the real frontend image (same
   ignore-drift pattern):
   ```bash
   gcloud run deploy $(terraform output -raw web_service_name) \
     --image ${REGION}-docker.pkg.dev/${PROJECT}/thinkingface/frontend:latest \
     --region ${REGION}
   ```
6. `api`'s CORS allow-list (`TF_ALLOWED_ORIGINS`) already defaults to `web`'s
   `*.run.app` URL (`google_cloud_run_v2_service.web.uri`) once step 3's
   apply has run, so cookie-authenticated writes from the browser (token
   management, repo settings, webhooks, ...) work out of the box. If you put
   a custom domain in front of `web` instead, set `web_public_url` to that
   domain and re-apply so the allow-list follows it.
7. Sanity-check the compact Job runs on schedule:
   ```bash
   gcloud scheduler jobs run thinkingface-compact-${ENVIRONMENT} --location ${REGION}   # manual trigger
   gcloud run jobs executions list --job $(terraform output -raw compact_job_name) --region ${REGION}
   ```
8. Sanity-check the gc Job's dry-run report before ever setting
   `gc_delete_enabled = true` (see "Reference-counted GC" above):
   ```bash
   gcloud scheduler jobs run thinkingface-gc-${ENVIRONMENT} --location ${REGION}   # manual trigger, dry-run by default
   gcloud run jobs executions list --job $(terraform output -raw gc_job_name) --region ${REGION}
   # then read the execution's logs to see what it would have deleted
   ```

If `api`'s public URL changes later (a new custom domain, a regenerated
`*.run.app` name, etc.), both step 3 (re-apply with the new `api_public_url`)
and step 4 (rebuild+redeploy `web` with the new build arg) need to be redone
-- the frontend value is baked into the image, not read at container start
(unless you built the same-origin image described under step 4, which reads
`API_URL` at start and only needs step 3).

## Notes on the runtime filesystem

`GIT_ROOT` (`/tmp/git`) and `TF_VIEWER_CACHE_DIR` (`/tmp/cache`) are tmpfs —
in-memory, and shared out of the same 8 GiB container memory budget as the
`git`/`pack-objects` processes. Both directories may be evicted or wiped
between requests or instances; that's expected and safe, since the actual
source of truth for git data is the WAL in GCS
(`docs/dev/continuity-design.md` §2/§9), not local disk. `TF_GIT_CACHE_BYTES`
(default 2 GiB, see `backend/internal/config`) bounds how much of that
budget the git repo LRU cache is allowed to use. `TF_VIEWER_CACHE_DIR` itself
is only used as WAL compaction's working directory now — the parquet viewer
reads objects from storage via range requests instead of caching them to
disk, so its budget (`TF_VIEWER_METADATA_CACHE_BYTES`, default 256 MiB) is a
small in-process heap allocation, not part of this tmpfs sizing.

## Validating without a GCP project

This is what CI (and this change) runs — no `apply`, no real project
required:

```bash
cd infra
terraform init -backend=false
terraform validate
```
