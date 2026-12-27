# houkago.server

Houkago backend API and content sync service.

The current `main` branch is a clean start for the backend content sync/read model MVP.

Legacy AWS/CodeDeploy-based server code is preserved in the `archive/aws-legacy-server` branch.
That legacy setup is not the current MVP baseline.

## MVP Direction

- `houkago.posts` remains the content source of truth.
- The database is not a canonical content store.
- The database will be used as an index/cache/read model for serving post data.
- The MVP supports manual full resync from a local `houkago.posts` checkout.
- The implementation baseline is Spring Boot 4.1.4, Jackson 3, Java 21, Gradle, MySQL, Flyway, and Actuator.
- Production-like runtime will use Docker Compose, Nginx, the Spring Boot app, and MySQL.
- Production application releases use immutable GHCR ARM64 image digests. Backend CI runs for every
  change, while automatic image publication and app deployment are limited to classified APP_ONLY changes.
- `commit_hash` stores the `houkago.posts` Git commit used for a sync.
- `checksum` tracks metadata plus `raw_body` changes during full resync.
- `source_hash` is not part of the read model.

## Local Run

Install Java 21, then run:

```bash
./gradlew bootRun
```

The default profile is `local`. It expects a MySQL database to be available unless overridden by
environment variables.

Required or useful environment variables:

```bash
HOUKAGO_DB_URL=jdbc:mysql://localhost:3306/houkago_content
HOUKAGO_DB_USERNAME=
HOUKAGO_DB_PASSWORD=
HOUKAGO_POSTS_CHECKOUT_PATH=/path/to/houkago.posts
HOUKAGO_RESYNC_ENABLED=false
HOUKAGO_RESYNC_POSTS_ROOT=/path/to/houkago.posts
HOUKAGO_RESYNC_COMMIT_HASH=example-commit-hash
SERVER_PORT=8080
```

Do not commit real credentials, tokens, server IPs, or production environment values.

## Manual Resync Runner

Manual full resync can be triggered once during application startup. It is disabled by default.

Example with placeholders:

```bash
./gradlew bootRun --args='--houkago.resync.enabled=true --houkago.resync.posts-root=/path/to/houkago.posts --houkago.resync.commit-hash=example-commit-hash'
```

The runner loads local `houkago.posts` files, validates metadata, and upserts the backend read model.
Manual full resync also retires rows for source files missing from the current scan. Deleted rows are
soft-deleted with `syncStatus = DELETED` and `visibility = PRIVATE`; the database stores those
values as `sync_status = 'deleted'` and `visibility = 'private'`.

The runner does not expose an HTTP sync endpoint and does not calculate the Git commit hash
automatically.

### One-shot Sync Mode

The `sync` Spring profile runs the same full resync service once with no web server, prints a
machine-readable result, and exits. The existing startup runner remains available outside the
`sync` profile for compatibility.

The production Compose file exposes this mode through an opt-in service that is not started by a
normal `up` command:

```bash
env -u HOUKAGO_SERVER_IMAGE -u HOUKAGO_SERVER_REVISION \
  -u HOUKAGO_DEPLOY_SPOOL_ROOT -u HOUKAGO_OPS_SPOOL_ROOT docker compose --project-name server \
  --env-file /opt/houkago/env/server.env \
  --env-file /opt/houkago/env/backend-release.env \
  -f /opt/houkago/runtime/compose.prod.yml \
  --profile sync \
  run --rm sync
```

The one-shot service uses the same application image, MySQL network, resync environment contract,
and read-only posts mount as the always-on app. It publishes no port and has no restart policy.
Flyway is disabled in one-shot mode so the always-on app remains the migration owner; run the
one-shot only after the deployed app has established the expected schema.

The dedicated ephemeral `asset-sync` service provides the manual public asset snapshot boundary.
It has no MySQL dependency, DB environment, or container network. The app and DB-backed `sync`
service do not mount the public asset root. Set the generation to the verified posts revision for
each run:

```bash
HOUKAGO_ASSET_PUBLICATION_GENERATION_ID="${POSTS_REVISION:?}" \
env -u HOUKAGO_SERVER_IMAGE -u HOUKAGO_SERVER_REVISION \
  -u HOUKAGO_DEPLOY_SPOOL_ROOT -u HOUKAGO_OPS_SPOOL_ROOT docker compose --project-name server \
  --env-file /opt/houkago/env/server.env \
  --env-file /opt/houkago/env/backend-release.env \
  -f /opt/houkago/runtime/compose.prod.yml \
  --profile asset-sync \
  run --rm \
  asset-sync
```

The default `publish` action stages and validates a published-only full snapshot under
`/opt/houkago/assets/releases`, then atomically points `/opt/houkago/assets/current` at the selected
generation. The runner also accepts `HOUKAGO_ASSET_PUBLICATION_ACTION=stage` and `activate` so the
Content Worker can keep activation after a successful database sync. Stage never changes `current`;
activate only accepts an already validated release for the exact generation. Neither action calls
frontend revalidation by itself.

The Content Worker stages the exact posts revision, runs database sync, activates the snapshot,
checks the API and assets, and requests frontend revalidation. Verify the deployed worker and
image before relying on the behavior described here.

An empty source scan fails before staging or writing rows. A nonempty all-private checkout can
publish an empty public view. Preflight checks schema limits, slug and source-path collisions,
metadata and layout. The DB transaction covers every upsert and missing-row retirement. A write
failure rolls them all back. Filesystem activation is a separate step. If it fails after the DB
commit, verify the active target and retry the same revision.

Production Compose sets `HOUKAGO_ASSET_PUBLICATION_RETAIN_GENERATIONS` to 5 by default. On a new
activation, keep the current and actual previous snapshots, the newest remaining generations
up to the configured count, and all snapshots less than seven days old. Set 0 to disable cleanup.
Manual execution outside Compose defaults to 0. Use at least 2 when enabling cleanup.

## Public Read API MVP

The current public post read API exposes only rows that are published, active, and public:

```http
GET /api/posts
GET /api/posts/{slug}
```

`GET /api/posts` returns paginated post summaries without `rawBody`. `GET /api/posts/{slug}` returns
one public post detail with `rawBody`, `assetBaseUrl`, nullable canonical `platform`/`problemId`, and
nullable minimal `newerPost`/`olderPost` navigation. Adjacent posts use the same global public
`postDate DESC, id DESC` order and projection queries that do not select another body.

Deleted rows are excluded from public list/detail APIs. An effective page offset above 2,147,483,647
returns HTTP 400. Slugs are NFC path segments of 1–200 Unicode letters, marks, numbers, dots, hyphens
or underscores. Category names, legacy aliases, `.` and `..` are reserved. Encode each segment once.

## Local Docker Smoke Test

The local Docker Compose setup is for development smoke tests only. It is not a production
deployment setup and does not include Nginx, HTTPS, scheduler, or production deployment automation.

Prepare a local `.env` file:

```bash
cp .env.example .env
```

Edit `.env` and set placeholder values:

```bash
HOUKAGO_POSTS_ROOT_HOST=/path/to/houkago.posts
HOUKAGO_RESYNC_ENABLED=true
HOUKAGO_RESYNC_COMMIT_HASH=example-commit-hash
```

`HOUKAGO_POSTS_ROOT_HOST` should point to a local checkout of `houkago.posts`. The compose file mounts
that directory read-only into the app container at `HOUKAGO_POSTS_ROOT_CONTAINER`.

Build and start the smoke test stack:

```bash
docker compose --env-file .env -f compose.dev.yml up --build
```

Useful checks:

```bash
docker compose --env-file .env -f compose.dev.yml logs app
docker compose --env-file .env -f compose.dev.yml exec mysql sh -lc 'mysql -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -e "select count(*) from post_read_models;"'
```

The app logs should show Flyway migration activity and, when `HOUKAGO_RESYNC_ENABLED=true`, the
manual resync summary. A deleted-handling smoke should show `deletedCount` when a previously synced
source file is missing from the mounted posts root. `MYSQL_HOST_PORT` exposes MySQL to the host for
local debugging only.

Stop the smoke test stack:

```bash
docker compose --env-file .env -f compose.dev.yml down
```

## OCI Backend Smoke Test

The OCI smoke setup verifies the backend app and MySQL on the single VM. Host Nginx is managed
outside this Compose stack. Check the HTTPS ingress and webhook workers independently.

Prerequisites on the OCI host:

- Docker Engine and the Docker Compose plugin are installed.
- `/opt/houkago/server` contains this repository.
- `/opt/houkago/posts` contains a read-only checkout source for `houkago.posts`.
- `/opt/houkago/env/server.env` exists only on the server and is not committed.
- `/opt/houkago/env/backend-release.env` identifies the current immutable Backend release and is
  root-owned outside the repository.

The managed runtime descriptor is `/opt/houkago/runtime/compose.prod.yml`.

For initial setup only, create a server-only env file from the example. Preserve any existing configuration.

```bash
test -e /opt/houkago/env/server.env || install -m 0600 .env.prod.example /opt/houkago/env/server.env
```

Create the secret-free release file from `ops/backend-deploy/backend-release.env.example` and set
the exact published digest and matching full Git revision. `app` and `sync` resolve through this
same file. Mutable tags are not accepted by the deploy worker.

### MySQL transport security

Before the first production start, provision a server-only TLS bundle. Run the reviewed
`ops/ci/prepare-mysql-tls.sh` as root with Bash and OpenSSL on Linux. Supply a **new** directory
outside the checkout and the locally available immutable JRE image ID (the backend image
contains `keytool`). The script refuses to overwrite a directory. It discards both signing keys
and outputs a server key, a certificate for `mysql` and `127.0.0.1` with its issuing intermediate,
the public root CA, the verification chain, and a public-only
PKCS#12 trust store. Verify that the selected MySQL image uses UID/GID 999 before provisioning.

```bash
# First installation only. Check the script and image ID before running as root.
bash ops/ci/prepare-mysql-tls.sh /opt/houkago/mysql-tls "$VERIFIED_JRE_IMAGE_ID"
openssl x509 -in /opt/houkago/mysql-tls/server/server-cert.pem -noout -enddate -checkend 7776000
```

MySQL requires secure transport and checks its certificate chain at startup. Both JDBC clients and the TCP healthcheck verify the server
identity. The database authenticates users with passwords. Client certificates are not required.
Only MySQL receives the server key. Its PID file lives in a private tmpfs. Check the certificate
regularly and start renewal at least 90 days before expiry. For a live rollout or rotation,
follow the [Oracle maintenance guide](https://github.com/HOKAGO-MEMORIES/houkago.docs/blob/main/operations/oracle/security-hardening.md).
Recreate both MySQL and the app under the maintenance lock after
backing up and verifying restore. Keep the old bundle and descriptor together for rollback.

### First start

Before manual resync, check the posts checkout status and commit hash:

```bash
git -C /opt/houkago/posts status --short --branch
git -C /opt/houkago/posts rev-parse HEAD
```

Use the verified commit hash for `HOUKAGO_RESYNC_COMMIT_HASH` and `POSTS_REVISION` in manual runs.

The following command starts the stack during initial provisioning. It can recreate containers and requires a separate rollout plan on a live host.

```bash
env -u HOUKAGO_SERVER_IMAGE -u HOUKAGO_SERVER_REVISION \
  -u HOUKAGO_DEPLOY_SPOOL_ROOT -u HOUKAGO_OPS_SPOOL_ROOT docker compose --project-name server \
  --env-file /opt/houkago/env/server.env \
  --env-file /opt/houkago/env/backend-release.env \
  -f /opt/houkago/runtime/compose.prod.yml \
  up -d
```

Security boundary for this smoke stack:

- MySQL is not published to the host.
- Spring Boot is bound to `127.0.0.1:8080` only.
- `/opt/houkago/posts` is mounted read-only at `/workspace/houkago.posts`.
- Host Nginx terminates HTTPS and redirects HTTP to HTTPS.

The `127.0.0.1:8080` binding is intentional network hardening. The app should not be reachable
directly from the public internet. Host Nginx handles public ingress on ports 80 and 443.

Useful smoke checks:

```bash
env -u HOUKAGO_SERVER_IMAGE -u HOUKAGO_SERVER_REVISION \
  -u HOUKAGO_DEPLOY_SPOOL_ROOT -u HOUKAGO_OPS_SPOOL_ROOT docker compose --project-name server \
  --env-file /opt/houkago/env/server.env \
  --env-file /opt/houkago/env/backend-release.env \
  -f /opt/houkago/runtime/compose.prod.yml \
  ps
env -u HOUKAGO_SERVER_IMAGE -u HOUKAGO_SERVER_REVISION \
  -u HOUKAGO_DEPLOY_SPOOL_ROOT -u HOUKAGO_OPS_SPOOL_ROOT docker compose --project-name server \
  --env-file /opt/houkago/env/server.env \
  --env-file /opt/houkago/env/backend-release.env \
  -f /opt/houkago/runtime/compose.prod.yml \
  logs --tail=100 app
curl -sS http://127.0.0.1:8080/actuator/health
curl -sS "http://127.0.0.1:8080/api/posts?size=3"
sudo ss -tulpn
```

Check the app logs for Flyway startup and the one-shot logs for the resync summary. The list API should not
return `rawBody`; detail responses for public posts include `rawBody`.

Historical OCI smoke result

```text
candidateCount=265
createdCount=265
updatedCount=0
touchedCount=0
totalUpsertedCount=265
deletedCount=0

DB rows:
total=265
active/public=258
active/private=7

API:
GET /actuator/health -> UP
GET /api/posts?size=3 -> 200
GET /api/posts/{slug} -> 200
```

MySQL 8.4 emitted a Flyway compatibility warning during smoke. This is not a smoke blocker because
migration, schema creation, manual resync, and API checks succeeded. Before production traffic,
revisit whether to keep MySQL 8.4 with a Flyway upgrade or pin MySQL to the 8.0 series.

## OCI Nginx HTTPS Ingress

`api.houkago.moe` is the public backend API subdomain.

Current ingress status:

- host Nginx is installed
- `/etc/nginx/sites-available/api.houkago.moe` proxies HTTP 80 to `http://127.0.0.1:8080`
- `/etc/nginx/sites-enabled/api.houkago.moe` enables the site
- external HTTPS list/detail smoke passed with HTTP 200
- list responses do not expose `rawBody`
- HTTP redirects to HTTPS with 301
- Nginx returns 404 for Actuator variants over HTTPS and after HTTP redirect
- Spring Boot remains bound to `127.0.0.1:8080`
- MySQL remains unpublished to the host
- Docker and Nginx services are enabled and active
- app and MySQL containers use the `unless-stopped` restart policy
- Certbot Snap automatic renewal is enabled and the renewal dry-run passes
- a planned reboot verified automatic recovery of TCP 80/443, Nginx HTTP/HTTPS, Docker, MySQL,
  Spring Boot, the external HTTPS API, redirect behavior, and Actuator blocking

The DNS A record and OCI TCP 80 ingress are verified. The host TCP 80 allow rule is persisted with
`netfilter-persistent` and a minimal `/etc/iptables/rules.v4`. Docker runtime chains are excluded
from that file. A planned reboot verified automatic recovery of SSH, the firewall rule, Docker,
Nginx, MySQL, Spring Boot, the external post API, and Actuator blocking.

TCP 443 is present in both the live INPUT chain and the minimal persistent `rules.v4`. A planned
reboot verified that TCP 80/443, the Nginx HTTP/HTTPS listeners, app/MySQL containers, external HTTPS
list/detail API, HTTP redirect, certificate connection, and Certbot renewal schedule recover without
manual service restarts. Spring Boot remains loopback-only and MySQL remains unpublished to the host.

The reboot-required package was `apparmor`; the kernel remained `6.17.0-1018-oracle` before and
after reboot. The versioned TLS snippet now configures one-day HSTS and nosniff. Verify live headers after rollout.

The OCI host does not build the Backend image. It pulls the exact GHCR digest recorded in the
release file.

## OCI Backend Deploy Worker

`POST /internal/deployments/backend` is the authenticated deploy request boundary. It remains
disabled by default in application configuration and is explicitly enabled in Production. It accepts
a delivery UUID, full Git revision, and allowlisted immutable GHCR digest, then atomically publishes
a minimal job under `/opt/houkago/deploy-jobs`. The job also records `receivedAt` and a short
`notBefore` boundary so the host worker does not begin replacing the request-serving app immediately
after publication.

The root-owned host worker is installed separately as
`/usr/local/sbin/houkago-backend-deploy-worker`. It acquires the deploy-domain lock and then the
shared `/opt/houkago/locks/backend-maintenance.lock`, verifies the ARM64 image labels and digest,
checks the Flyway migration gate, and recreates only `app`. Content sync uses its own domain lock
followed by the same maintenance lock. Both lock waits are bounded.

Both release workers use private work directories under their state roots. They clear host spool
overrides before invoking Compose. The container Ops spool must be nested under the deployment
spool, with read-only processing, succeeded and failed mounts for both queues. The target classifier
runs as the non-root Git user without supplementary groups. Confirm Linux `setpriv` is available.
A deployment transition records the old and target releases before replacement. On restart the
worker reconciles the running image and MySQL identity before finalizing or restoring the release.
An unresolved marker defers content and Ops jobs. Preserve the journal and marker until recovery.

A 202 acknowledges enqueueing. A 200 on retry signals a duplicate. Check the terminal worker state
for either response. The detail check uses the first public post and skips detail for an empty list.

### Worker operations

```bash
sudo houkago-backend-deploy-worker status
sudo houkago-backend-deploy-worker retry "$DELIVERY_ID"
sudo houkago-backend-deploy-worker rollback
sudo houkago-backend-deploy-worker dry-run "$JOB_FILE"
```

`rollback` restores the previous successful application image only. It never rolls back database
schema. Any revision containing Flyway migration files is fail-closed for manual compatibility
review. The single-app recreate path uses graceful Spring shutdown and a 30-second Compose stop
grace, but a short 502 window remains possible; this is not a zero-downtime deployment design.

The systemd path/service and worker sources live in `ops/systemd` and `ops/backend-deploy`. The
Production path is enabled and the service remains an idle oneshot when the queue is empty. Verified
APP_ONLY `main` revisions flow from Backend CI through immutable ARM64 image publication to this
endpoint. NO_PRODUCTION_IMPACT revisions stop after CI, while APP_AND_OPS and CONTROL_PLANE revisions
remain blocked from automatic Production deployment.

## OCI Ops Reconcile Worker

Verified OPS_ONLY `main` revisions use a separate capability and release state:

```text
Backend CI classification artifact
-> POST /internal/deployments/ops
-> /opt/houkago/deploy-jobs/ops
-> houkago-ops-reconcile.path
-> root-owned allowlisted reconcile
-> /opt/houkago/ops-state/current.json and previous.json
```

The Worker verifies full-SHA main ancestry, FF-only host checkout, managed-file drift and the shared
maintenance lock before staging and validating allowlisted operations files. It backs up affected live
files before atomic install and restores them without advancing ops state when validation or install
fails. The managed Production descriptor is `/opt/houkago/runtime/compose.prod.yml`; all Worker Compose
calls pin project name `server` so moving the descriptor does not change container names or networks.

Normal OPS_ONLY reconcile does not publish an image, recreate `app`, or restart MySQL. Production E2E
verified request acceptance, Worker success, current/previous ops state, installed hashes, empty active
queues, and unchanged app/MySQL container IDs and restart counts.

## Verification

```bash
python3 -B -m unittest discover -s ops/ci -v
python3 -B ops/ops-reconcile/test_houkago_ops_reconcile_worker.py
./gradlew test bootJar
bash ops/ci/test-runtime-config.sh
# Linux runners with systemd-analyze
bash ops/ci/test-worker-units.sh
```

Set `HOUKAGO_POSTS_COMPATIBILITY_ROOT` to an absolute local checkout path to include real source
compatibility tests. The runtime configuration checks use disposable MySQL and Nginx containers.
The current tests validate the application context and health endpoints. MySQL Testcontainers-based
integration tests validate Flyway migration and repository behavior for the post read model.

The repository integration test requires Docker because it starts a MySQL Testcontainer.

## Not Implemented Yet

- automatic Git commit hash lookup
- coordinated Production rollout for APP_AND_OPS changes
- blue/green or multi-app zero-downtime deployment

## Reference Documentation

Detailed architecture, API, content schema, deployment, and sync rules live in `houkago.docs`.

Start with:

- `houkago.docs/architecture/backend-content-sync.md`
- `houkago.docs/api/backend-content-api.md`
- `houkago.docs/architecture/deployment.md`
- `houkago.docs/architecture/overview.md`
- `houkago.docs/decisions/architecture-history.md`
- `houkago.docs/guides/content/content-schema.md`
