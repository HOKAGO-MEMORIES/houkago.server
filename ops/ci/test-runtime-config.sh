#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# These checks run in disposable containers without external ports or host mounts.
export MYSQL_USER=fixture MYSQL_DATABASE=fixture MYSQL_PASSWORD=fixture MYSQL_ROOT_PASSWORD=fixture_root
export HOUKAGO_PUBLIC_ASSET_ORIGIN=https://example.invalid HOUKAGO_SERVER_IMAGE=example.invalid/test:ci
export HOUKAGO_POSTS_ROOT_HOST=/tmp
project="houkago-check-$$-${RANDOM}"
compose() {
    docker compose --env-file /dev/null --project-name "$project" "$@"
}

for config in compose.prod.yml compose.dev.yml; do
    compose -f "$config" --profile '*' config --format json | python3 -c '
import json, sys
services = json.load(sys.stdin)["services"]
for name, service in services.items():
    options = service["logging"]["options"]
    if options.get("max-size") != "10m" or options.get("max-file") != "3":
        raise SystemExit(f"unbounded Docker logs for {name}")
command = services["mysql"]["healthcheck"]["test"][-1]
if "SELECT 1" not in command or "-p$" in command or "-u root" in command:
    raise SystemExit("expected an authenticated application database check without password arguments")
'
done

# Retain the production healthcheck verbatim, with synthetic credentials only.
fixture="$(compose -f compose.prod.yml config --format json | python3 -c '
import json, sys
source = json.load(sys.stdin)["services"]["mysql"]
service = {key:source[key] for key in ("image", "healthcheck")}
service.update(network_mode="none", tmpfs=["/var/lib/mysql"], environment={
    "MYSQL_USER":"fixture", "MYSQL_DATABASE":"fixture", "MYSQL_ROOT_PASSWORD":"fixture_root",
    "MYSQL_PASSWORD":"""fixture# with"quotes""",
})
print(json.dumps({"services":{"mysql":service}}))
')"
database() { compose -f - "$@" <<< "$fixture"; }
trap 'database down --timeout 5' EXIT
database up -d --wait --wait-timeout 90
container="$(database ps -q mysql)"
test -n "$container"
check="$(docker inspect --format '{{index .Config.Healthcheck.Test 3}}' "$container")"
if docker exec -e MYSQL_PASSWORD=wrong "$container" bash -ec "$check" >/dev/null 2>&1; then
    echo "Database check must fail on wrong credentials" >&2
    exit 1
fi
docker exec "$container" bash -ec 'test -z "$(find /dev/shm -name "mysql-health.*" -print -quit)"'

{
    echo 'events {} http {'
    cat ops/nginx/houkago-webhook-rate-limit.conf
    echo 'server { listen 127.0.0.1:8080; return 204; }'
    echo 'server { listen 127.0.0.1:8081;'
    cat ops/nginx/github-posts-webhook.location.conf
    echo '} }'
} | docker run -i --rm --network none --entrypoint sh nginx:stable-alpine -ec '
    cat > /tmp/fixture.conf
    nginx -t -c /tmp/fixture.conf
    nginx -c /tmp/fixture.conf
    request() { curl --max-time 4 -sS -o /dev/null -w "%{http_code}" "$@"; }
    root=http://127.0.0.1:8081/internal
    test "$(request "$root/deployments/ops")" = 405
    test "$(request "$root/other")" = 404
    test "$(request -d ok "$root/webhooks/github/posts")" = 204
    for route in ops backend; do
        test "$(request -d ok "$root/deployments/$route")" = 204
        test "$(head -c 4097 /dev/zero | request --data-binary @- "$root/deployments/$route")" = 413
    done
    for i in 1 2 3 4 5; do last=$(request -d ok "$root/deployments/ops"); done
    test "$last" = 429
'
