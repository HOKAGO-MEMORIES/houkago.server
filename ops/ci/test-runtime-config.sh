#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# Only disposable test certificates may be mounted. Never mount application data.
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

# Retain the production command and healthcheck, with synthetic credentials only.
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
export TLS_FIXTURE="$scratch/tls"
bash ops/ci/prepare-mysql-tls.sh "$TLS_FIXTURE"
# The disposable key resides under a 0700 parent on the runner. The private
# test mount must be readable by the image user on a non-root Docker host.
if [[ $EUID -ne 0 ]]; then chmod 0444 "$TLS_FIXTURE/server/server-key.pem"; fi
fixture="$(compose -f compose.prod.yml --profile sync config --format json | python3 -c '
import os
import json, sys
services = json.load(sys.stdin)["services"]
source = services["mysql"]
service = {key:source[key] for key in ("image", "command", "healthcheck")}
tls = [m for m in source["volumes"] if m["target"] == "/run/db-tls"]
if tls or any(opt.startswith(("--ssl-", "--require-secure-transport")) for opt in source["command"]):
    assert len(tls) == 1 and tls[0]["read_only"] and not tls[0]["bind"]["create_host_path"]
    assert "--require-secure-transport=ON" in source["command"]
    if any(opt.startswith(("--ssl-ca=", "--tls-certificates-enforced-validation")) for opt in source["command"]):
        assert "--ssl-ca=/run/db-tls/chain.pem" in source["command"]
        assert "--tls-certificates-enforced-validation=ON" in source["command"]
    assert "--ssl-mode=VERIFY_IDENTITY" in source["healthcheck"]["test"][-1]
    for name in ("app", "sync"):
        client = services[name]
        url = client["environment"]["HOUKAGO_DB_URL"]
        assert "sslMode=VERIFY_IDENTITY" in url and "fallbackToSystemTrustStore=false" in url
        assert "trustCertificateKeyStoreUrl=file:/run/db-trust.p12" in url
        stores = [m for m in client["volumes"] if m["target"] == "/run/db-trust.p12"]
        assert len(stores) == 1 and stores[0]["read_only"] and not stores[0]["bind"]["create_host_path"]
        assert not any(m["source"] == tls[0]["source"] for m in client["volumes"])
    service["volumes"] = [dict(tls[0], source=os.environ["TLS_FIXTURE"] + "/server")]
    service["extra_hosts"] = ["untrusted.invalid:127.0.0.1"]
service.update(network_mode="none", tmpfs=["/var/lib/mysql"], environment={
    "MYSQL_USER":"fixture", "MYSQL_DATABASE":"fixture", "MYSQL_ROOT_PASSWORD":"fixture_root",
    "MYSQL_PASSWORD":"""fixture# with"quotes""",
})
service["tmpfs"].extend(source.get("tmpfs", []))
print(json.dumps({"services":{"mysql":service}}))
')"
database() { compose -f - "$@" <<< "$fixture"; }
trap 'database down --timeout 10; rm -rf -- "$scratch"' EXIT
database up -d --wait --wait-timeout 90
container="$(database ps -q mysql)"
test -n "$container"
check="$(docker inspect --format '{{index .Config.Healthcheck.Test 3}}' "$container")"
if docker inspect --format '{{json .Config.Cmd}}' "$container" | grep -q -- '--tls-certificates-enforced-validation=ON'; then
    # Only the disposable image's --initialize-insecure phase may log MY-010453.
    # Check every other startup warning, including failed issuer verification.
    docker logs "$container" 2>&1 | awk '
        /\[ERROR\]/ || (/\[Warning\]/ && !/\[MY-010453\]/) {
            print "Unexpected MySQL startup warning or error" > "/dev/stderr"
            failed = 1
        }
        END { exit failed }
    '
fi
if docker exec -e MYSQL_PASSWORD=wrong "$container" bash -ec "$check" >/dev/null 2>&1; then
    echo "Database check must fail on wrong credentials" >&2
    exit 1
fi
if [[ "$check" == *--ssl-mode=VERIFY_IDENTITY* ]]; then
    reject_probe() {
        local output
        if output="$(docker exec "$container" bash -ec "$1" 2>&1)" || [[ "$output" != *"ERROR $2 "* ]]; then
            echo "Expected rejection by MySQL with error $2" >&2
            exit 1
        fi
    }
    reject_probe "${check/--ssl-mode=VERIFY_IDENTITY/--ssl-mode=DISABLED}" 3159
    reject_probe "${check/--host=127.0.0.1/--host=untrusted.invalid}" 2026
    docker exec "$container" sh -ec '
        test "$(stat -c "%a:%u:%g" /run/db-pid)" = "700:$(id -u mysql):$(id -g mysql)"
        test -s /run/db-pid/mysqld.pid'
    if docker logs "$container" 2>&1 | grep -E 'MY-010068|MY-011810'; then
        echo "Unexpected CA or PID path warning" >&2
        exit 1
    fi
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
