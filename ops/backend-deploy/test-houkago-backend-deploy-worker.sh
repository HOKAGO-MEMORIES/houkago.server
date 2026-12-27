#!/usr/bin/env bash

set -euo pipefail

readonly SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly WORKER_SCRIPT="${SCRIPT_DIRECTORY}/houkago-backend-deploy-worker"
readonly SERVICE_UNIT="${SCRIPT_DIRECTORY}/../systemd/houkago-backend-deploy.service"
readonly PATH_UNIT="${SCRIPT_DIRECTORY}/../systemd/houkago-backend-deploy.path"
readonly TEMPORARY_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/houkago-deploy-worker-test.XXXXXX")"
readonly SPOOL_ROOT_FIXTURE="${TEMPORARY_ROOT}/deploy-jobs"
readonly STATE_ROOT_FIXTURE="${TEMPORARY_ROOT}/deploy-state"
readonly SERVER_ROOT_FIXTURE="${TEMPORARY_ROOT}/server"
readonly SERVER_ENV_FIXTURE="${TEMPORARY_ROOT}/server.env"
readonly RELEASE_ENV_FIXTURE="${TEMPORARY_ROOT}/backend-release.env"
readonly PREVIOUS_RELEASE_ENV_FIXTURE="${STATE_ROOT_FIXTURE}/previous-release.env"
readonly OPS_STATE_FILE_FIXTURE="${TEMPORARY_ROOT}/ops-current.json"
readonly MAINTENANCE_LOCK_FIXTURE="${TEMPORARY_ROOT}/backend-maintenance.lock"
readonly WORKER_ENV_FIXTURE="${TEMPORARY_ROOT}/backend-deploy-worker.env"
readonly IMAGE_REPOSITORY_FIXTURE="ghcr.io/hokago-memories/houkago.server"
readonly OLD_REVISION="1111111111111111111111111111111111111111"
readonly NEW_REVISION="2222222222222222222222222222222222222222"
readonly NEXT_REVISION="3333333333333333333333333333333333333333"
readonly OLD_IMAGE="${IMAGE_REPOSITORY_FIXTURE}@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
readonly NEW_IMAGE="${IMAGE_REPOSITORY_FIXTURE}@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
readonly NEXT_IMAGE="${IMAGE_REPOSITORY_FIXTURE}@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

cleanup_fixture() {
	rm -rf -- "$TEMPORARY_ROOT"
}
trap cleanup_fixture EXIT

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

assert_file() {
	[[ -f "$1" ]] || fail "missing file: $1"
}

assert_equals() {
	local expected="$1" actual="$2" message="$3"
	[[ "$expected" == "$actual" ]] || fail "${message}: expected=${expected} actual=${actual}"
}

write_release() {
	local path="$1" image="$2" revision="$3"
	cat > "$path" <<EOF
HOUKAGO_SERVER_IMAGE=${image}
HOUKAGO_SERVER_REVISION=${revision}
HOUKAGO_SERVER_SCHEMA_COMPATIBILITY=unchanged
EOF
	chmod 0644 "$path"
}

write_ops_state() {
	local revision="$1"
	printf '{"managedFiles":{},"recordedAt":"2026-08-13T00:00:00Z","revision":"%s","version":1}\n' \
		"$revision" > "$OPS_STATE_FILE_FIXTURE"
	chmod 0600 "$OPS_STATE_FILE_FIXTURE"
}

write_job() {
	local directory="$1" delivery_id="$2" revision="$3" image="$4"
	cat > "${directory}/${delivery_id}.json" <<EOF
{"deliveryId":"${delivery_id}","revision":"${revision}","image":"${image}","receivedAt":"2026-08-13T00:00:00Z","notBefore":"2026-08-13T00:00:05Z"}
EOF
	chmod 0640 "${directory}/${delivery_id}.json"
}

reset_spool() {
	local directory
	for directory in .tmp incoming processing succeeded failed; do
		find "${SPOOL_ROOT_FIXTURE}/${directory}" -maxdepth 1 -type f -delete
	done
	current_processing_path=""
	temporary_paths=()
	failures=0
	queue_blocked=false
}

mkdir -p "$SERVER_ROOT_FIXTURE" "$STATE_ROOT_FIXTURE"
chmod 0700 "$STATE_ROOT_FIXTURE"
for directory in .tmp incoming processing succeeded failed; do
	mkdir -p "${SPOOL_ROOT_FIXTURE}/${directory}"
done
: > "$SERVER_ENV_FIXTURE"
: > "$WORKER_ENV_FIXTURE"
printf 'services: {}\n' > "${SERVER_ROOT_FIXTURE}/compose.prod.yml"
write_release "$RELEASE_ENV_FIXTURE" "$OLD_IMAGE" "$OLD_REVISION"
write_ops_state "$OLD_REVISION"

export HOUKAGO_DEPLOY_WORKER_ENV_FILE="$WORKER_ENV_FIXTURE"
export HOUKAGO_DEPLOY_SPOOL_ROOT="$SPOOL_ROOT_FIXTURE"
export HOUKAGO_DEPLOY_STATE_ROOT="$STATE_ROOT_FIXTURE"
export HOUKAGO_SERVER_ROOT="$SERVER_ROOT_FIXTURE"
export HOUKAGO_SERVER_ENV="$SERVER_ENV_FIXTURE"
export HOUKAGO_RELEASE_ENV="$RELEASE_ENV_FIXTURE"
export HOUKAGO_PREVIOUS_RELEASE_ENV="$PREVIOUS_RELEASE_ENV_FIXTURE"
export HOUKAGO_OPS_STATE_FILE="$OPS_STATE_FILE_FIXTURE"
export HOUKAGO_MAINTENANCE_LOCK_FILE="$MAINTENANCE_LOCK_FIXTURE"
export HOUKAGO_MAINTENANCE_LOCK_TIMEOUT_SECONDS=1
export HOUKAGO_DEPLOY_STARTUP_ATTEMPTS=1
export HOUKAGO_DEPLOY_STARTUP_INTERVAL_SECONDS=0
export HOUKAGO_IMAGE_REPOSITORY="$IMAGE_REPOSITORY_FIXTURE"

flock_mode=success
flock() {
	[[ "$flock_mode" != "busy" ]]
}

# shellcheck source=houkago-backend-deploy-worker
source "$WORKER_SCRIPT"
ensure_private_workspace

# Keep every runtime assertion local, including interrupted deployment tests.
active_image="$OLD_IMAGE"
docker() {
	case "$*" in
		"image inspect --format {{.Id}} "*) printf '%s\n' "${!#}" ;;
		"inspect --format {{.Image}} $APP_CONTAINER") printf '%s\n' "$active_image" ;;
		"inspect --format {{.State.Running}} $APP_CONTAINER") printf 'true\n' ;;
		"inspect --format {{.Id}} $MYSQL_CONTAINER") printf 'mysql-id\n' ;;
		*) fail "unexpected Docker operation" ;;
	esac
}

test_private_workspace() (
	assert_equals "$STATE_ROOT/work" "$TEMPORARY_DIRECTORY" "private worker path"
	[[ ! -L "$TEMPORARY_DIRECTORY" ]] || fail "symlink worker path"
	chmod 0770 "$TEMPORARY_DIRECTORY"
	if ensure_private_workspace 2>/dev/null; then fail "group writable work directory accepted"; fi
	chmod 0700 "$TEMPORARY_DIRECTORY"
	rmdir "$TEMPORARY_DIRECTORY"
	ln -s "$SPOOL_ROOT/.tmp" "$TEMPORARY_DIRECTORY"
	if dispatch status 2>/dev/null; then fail "spool symlink accepted by CLI"; fi
	unlink "$TEMPORARY_DIRECTORY"
	ensure_private_workspace || fail "workspace was not restored"
)

test_job_validation() {
	local delivery_id="11111111-1111-4111-8111-111111111111"
	local output
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	output="$(validate_job "${INCOMING_DIRECTORY}/${delivery_id}.json")" || fail "valid job rejected"
	assert_equals "$delivery_id" "$(printf '%s\n' "$output" | sed -n '1p')" "delivery id"
	assert_equals "$NEW_REVISION" "$(printf '%s\n' "$output" | sed -n '2p')" "revision"
	assert_equals "$NEW_IMAGE" "$(printf '%s\n' "$output" | sed -n '3p')" "image"

	printf '{"deliveryId":"%s","revision":"%s","image":"%s:latest","receivedAt":"2026-08-13T00:00:00Z","notBefore":"2026-08-13T00:00:05Z"}\n' \
		"$delivery_id" "$NEW_REVISION" "$IMAGE_REPOSITORY_FIXTURE" > "${INCOMING_DIRECTORY}/${delivery_id}.json"
	if validate_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null 2>&1; then
		fail "mutable tag accepted"
	fi
	printf '{"deliveryId":"%s","revision":"%s","image":"ghcr.io/other/houkago.server@sha256:%s","receivedAt":"2026-08-13T00:00:00Z","notBefore":"2026-08-13T00:00:05Z"}\n' \
		"$delivery_id" "$NEW_REVISION" "$(printf 'b%.0s' {1..64})" > "${INCOMING_DIRECTORY}/${delivery_id}.json"
	if validate_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null 2>&1; then
		fail "wrong repository accepted"
	fi
	printf '{"deliveryId":"%s","revision":"%s","image":"%s@sha256:short","receivedAt":"2026-08-13T00:00:00Z","notBefore":"2026-08-13T00:00:05Z"}\n' \
		"$delivery_id" "$NEW_REVISION" "$IMAGE_REPOSITORY_FIXTURE" > "${INCOMING_DIRECTORY}/${delivery_id}.json"
	if validate_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null 2>&1; then
		fail "invalid digest accepted"
	fi
	reset_spool
}

test_successful_deploy_and_response_grace_order() (
	local delivery_id="22222222-2222-4222-8222-222222222222"
	local output grace_line recreate_line
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	rm -f -- "$PREVIOUS_RELEASE_ENV"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	wait_until_not_before() {
		log "phase=request_grace status=COMPLETE receivedAt=$1 notBefore=$2 readyAt=2026-08-13T00:00:06Z"
	}
	load_ops_revision() { printf '%s\n' "$OLD_REVISION"; }
	verify_cross_release_compatibility() { return 0; }
	verify_migration_gate() { return 0; }
	verify_artifact() { return 0; }
	verify_compose_resolution() { [[ "$2" == "$NEW_IMAGE" ]]; }
	container_id() { printf 'mysql-id\n'; }
	recreate_app() {
		active_image="$2"
		log "phase=app_recreate status=STARTED at=2026-08-13T00:00:07Z image=$2"
		return 0
	}

	output="$(process_job "${INCOMING_DIRECTORY}/${delivery_id}.json")" || fail "valid deploy failed"
	assert_file "${SUCCEEDED_DIRECTORY}/${delivery_id}.json"
	assert_equals "$NEW_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "current image"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$PREVIOUS_RELEASE_ENV" | sed -n '1p')" "previous image"
	grace_line="$(printf '%s\n' "$output" | grep -n 'phase=request_grace' | cut -d: -f1)"
	recreate_line="$(printf '%s\n' "$output" | grep -n 'phase=app_recreate' | cut -d: -f1)"
	(( grace_line < recreate_line )) || fail "app recreate started before request grace completed"
)

test_same_release_is_noop() (
	local delivery_id="88888888-8888-4888-8888-888888888888"
	local output
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	rm -f -- "$PREVIOUS_RELEASE_ENV"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$OLD_REVISION" "$OLD_IMAGE"
	wait_until_not_before() { return 0; }
	load_ops_revision() { fail "same release read Ops state"; }
	verify_cross_release_compatibility() { fail "same release checked compatibility"; }
	verify_migration_gate() { fail "same release checked migrations"; }
	verify_artifact() { fail "same release pulled an artifact"; }
	verify_compose_resolution() { fail "same release resolved Compose"; }
	recreate_app() { fail "same release recreated app"; }

	output="$(process_job "${INCOMING_DIRECTORY}/${delivery_id}.json")" || fail "same release failed"
	assert_file "${SUCCEEDED_DIRECTORY}/${delivery_id}.json"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "same release current image"
	assert_equals "$OLD_REVISION" "$(validate_release_env "$RELEASE_ENV" | sed -n '2p')" "same release current revision"
	[[ ! -e "$PREVIOUS_RELEASE_ENV" ]] || fail "same release created previous state"
	printf '%s\n' "$output" | grep -Fq 'operation=already_current' \
		|| fail "same release no-op was not logged"
)

test_migration_gate_is_fail_closed() (
	local delivery_id="33333333-3333-4333-8333-333333333333"
	local recreate_marker="${TEMPORARY_ROOT}/migration-recreate-called"
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	rm -f -- "$PREVIOUS_RELEASE_ENV"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	wait_until_not_before() { return 0; }
	load_ops_revision() { printf '%s\n' "$OLD_REVISION"; }
	verify_cross_release_compatibility() { return 0; }
	verify_migration_gate() { return 2; }
	verify_artifact() { fail "migration-gated job pulled an artifact"; }
	recreate_app() { : > "$recreate_marker"; }

	if process_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null; then
		fail "migration-gated job succeeded"
	fi
	assert_file "${FAILED_DIRECTORY}/${delivery_id}.json"
	[[ ! -e "$recreate_marker" ]] || fail "migration-gated job recreated app"
)

test_health_failure_rolls_back_without_changing_release() (
	local delivery_id="44444444-4444-4444-8444-444444444444"
	local call_count_file="${TEMPORARY_ROOT}/recreate-count"
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	rm -f -- "$PREVIOUS_RELEASE_ENV"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	printf '0\n' > "$call_count_file"
	wait_until_not_before() { return 0; }
	load_ops_revision() { printf '%s\n' "$OLD_REVISION"; }
	verify_cross_release_compatibility() { return 0; }
	verify_migration_gate() { return 0; }
	verify_artifact() { return 0; }
	verify_compose_resolution() { return 0; }
	container_id() { printf 'mysql-id\n'; }
	recreate_app() {
		local count
		active_image="$2"
		count="$(cat "$call_count_file")"
		count=$((count + 1))
		printf '%s\n' "$count" > "$call_count_file"
		[[ "$count" -gt 1 ]]
	}

	if process_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null; then
		fail "unhealthy candidate succeeded"
	fi
	assert_file "${FAILED_DIRECTORY}/${delivery_id}.json"
	assert_equals "2" "$(cat "$call_count_file")" "candidate plus rollback recreate count"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "release after rollback"
)

test_compatibility_block_has_no_deployment_side_effect() (
	local delivery_id="12121212-1212-4212-8212-121212121212"
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	rm -f -- "$PREVIOUS_RELEASE_ENV"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	wait_until_not_before() { return 0; }
	load_ops_revision() { printf '%s\n' "$OLD_REVISION"; }
	verify_cross_release_compatibility() { return 3; }
	verify_migration_gate() { fail "blocked job checked migrations"; }
	verify_artifact() { fail "blocked job pulled an artifact"; }
	verify_compose_resolution() { fail "blocked job resolved Compose"; }
	recreate_app() { fail "blocked job recreated app"; }

	if process_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null; then
		fail "compatibility-blocked job succeeded"
	fi
	assert_file "${FAILED_DIRECTORY}/${delivery_id}.json"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "blocked current image"
	assert_equals "$OLD_REVISION" "$(validate_release_env "$RELEASE_ENV" | sed -n '2p')" "blocked current revision"
	[[ ! -e "$PREVIOUS_RELEASE_ENV" ]] || fail "blocked job changed previous release state"
)

test_invalid_ops_state_has_no_deployment_side_effect() (
	local delivery_id="13131313-1313-4313-8313-131313131313"
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	wait_until_not_before() { return 0; }
	load_ops_revision() { return 1; }
	verify_cross_release_compatibility() { fail "invalid Ops state reached compatibility gate"; }
	verify_artifact() { fail "invalid Ops state pulled an artifact"; }
	recreate_app() { fail "invalid Ops state recreated app"; }

	if process_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null; then
		fail "invalid Ops state job succeeded"
	fi
	assert_file "${FAILED_DIRECTORY}/${delivery_id}.json"
	assert_equals "$OLD_REVISION" "$(validate_release_env "$RELEASE_ENV" | sed -n '2p')" "invalid state current revision"
)

test_ops_state_validation_contract() (
	write_ops_state "$OLD_REVISION"
	assert_equals "$OLD_REVISION" "$(load_ops_revision)" "valid Ops state revision"

	rm -f -- "$OPS_STATE_FILE"
	if load_ops_revision >/dev/null 2>&1; then
		fail "missing Ops state was accepted"
	fi

	printf '{"managedFiles":{},"recordedAt":"2026-08-13T00:00:00Z","revision":"bad","version":1}\n' \
		> "$OPS_STATE_FILE"
	if load_ops_revision >/dev/null 2>&1; then
		fail "malformed Ops revision was accepted"
	fi

	printf '{"managedFiles":{"compose.prod.yml":{"target":"","sha256":"bad"}},"recordedAt":"2026-08-13T00:00:00Z","revision":"%s","version":1}\n' \
		"$OLD_REVISION" > "$OPS_STATE_FILE"
	if load_ops_revision >/dev/null 2>&1; then
		fail "malformed Ops managed file state was accepted"
	fi

	write_ops_state "$OLD_REVISION"
)

test_release_state_failure_restores_app_and_state() (
	local processing_path="${PROCESSING_DIRECTORY}/77777777-7777-4777-8777-777777777777.json"
	local candidate_env="${TEMPORARY_DIRECTORY}/candidate-release-fixture"
	local atomic_count_file="${TEMPORARY_ROOT}/atomic-count"
	local rollback_marker="${TEMPORARY_ROOT}/release-state-rollback-called"
	reset_spool
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	write_release "$PREVIOUS_RELEASE_ENV" "$NEXT_IMAGE" "$NEXT_REVISION"
	write_release "$candidate_env" "$NEW_IMAGE" "$NEW_REVISION"
	write_job "$PROCESSING_DIRECTORY" "77777777-7777-4777-8777-777777777777" "$NEW_REVISION" "$NEW_IMAGE"
	printf '0\n' > "$atomic_count_file"
	atomic_install_release() {
		local count
		count="$(cat "$atomic_count_file")"
		count=$((count + 1))
		printf '%s\n' "$count" > "$atomic_count_file"
		[[ "$count" -ne 2 ]] || return 1
		cp -- "$1" "$2"
	}
	recreate_app() { active_image="$2"; }
	rollback_release() {
		active_image="$(validate_release_env "$1" | sed -n '1p')"
		assert_equals "$OLD_IMAGE" "$active_image" "rollback image"
		: > "$rollback_marker"
	}

	if apply_transition "$candidate_env" "${processing_path##*/}" "mysql-id"; then
		fail "release-state failure succeeded"
	fi
	assert_file "$rollback_marker"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "restored current image"
	assert_equals "$NEXT_IMAGE" "$(validate_release_env "$PREVIOUS_RELEASE_ENV" | sed -n '1p')" "restored previous image"
	assert_file "$FAILED_DIRECTORY/${processing_path##*/}"
	[[ ! -e "$TRANSITION" && ! -e "$PENDING_MARKER" ]] || fail "restoration left a pending transition"
)

test_maintenance_lock_contention_keeps_job_queued() (
	local delivery_id="55555555-5555-4555-8555-555555555555"
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	rm -f -- "$PREVIOUS_RELEASE_ENV"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	wait_until_not_before() { return 0; }
	load_ops_revision() { fail "contended job read Ops state"; }
	flock_mode=busy
	process_job "${INCOMING_DIRECTORY}/${delivery_id}.json" >/dev/null \
		|| fail "lock contention should leave a queued job"
	assert_file "${INCOMING_DIRECTORY}/${delivery_id}.json"
	[[ ! -e "${PROCESSING_DIRECTORY}/${delivery_id}.json" ]] || fail "contended job moved to processing"
)

test_cleanup_recovers_processing_job() (
	local delivery_id="66666666-6666-4666-8666-666666666666"
	reset_spool
	write_job "$PROCESSING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	current_processing_path="${PROCESSING_DIRECTORY}/${delivery_id}.json"
	cleanup
	assert_file "${FAILED_DIRECTORY}/${delivery_id}.json"
)

test_main_drains_multiple_jobs_in_order() (
	local first_id="88888888-8888-4888-8888-888888888888"
	local second_id="99999999-9999-4999-8999-999999999999"
	local order_file="${TEMPORARY_ROOT}/queue-order"
	reset_spool
	write_job "$INCOMING_DIRECTORY" "$second_id" "$NEXT_REVISION" "$NEXT_IMAGE"
	write_job "$INCOMING_DIRECTORY" "$first_id" "$NEW_REVISION" "$NEW_IMAGE"
	process_job() {
		local path="$1"
		printf '%s\n' "$(basename "$path")" >> "$order_file"
		mv -- "$path" "${SUCCEEDED_DIRECTORY}/$(basename "$path")"
	}
	main >/dev/null || fail "queue drain failed"
	assert_equals "${first_id}.json" "$(sed -n '1p' "$order_file")" "first queued job"
	assert_equals "${second_id}.json" "$(sed -n '2p' "$order_file")" "second queued job"
)

test_manual_rollback_swaps_release_state() (
	reset_spool
	write_release "$RELEASE_ENV" "$NEW_IMAGE" "$NEW_REVISION"
	write_release "$PREVIOUS_RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	container_id() { printf 'mysql-id\n'; }
	active_image="$NEW_IMAGE"
	rollback_release() { active_image="$(validate_release_env "$1" | sed -n '1p')"; }
	manual_rollback >/dev/null || fail "manual rollback failed"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "rollback current image"
	assert_equals "$NEW_IMAGE" "$(validate_release_env "$PREVIOUS_RELEASE_ENV" | sed -n '1p')" "rollback previous image"
)

test_manual_rollback_recovers_state_write_failure() (
	local fail_at="$1" writes=0
	reset_spool
	write_release "$RELEASE_ENV" "$NEW_IMAGE" "$NEW_REVISION"
	write_release "$PREVIOUS_RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	active_image="$NEW_IMAGE"
	rollback_release() { active_image="$(validate_release_env "$1" | sed -n '1p')"; }
	atomic_install_release() {
		writes=$((writes + 1))
		[[ "$writes" != "$fail_at" ]] || return 1
		cp -- "$1" "$2"
	}
	if manual_rollback >/dev/null; then fail "manual state failure reported success"; fi
	[[ "$writes" -ge "$fail_at" ]] || fail "did not reach injected failure"
	assert_equals "$NEW_IMAGE" "$active_image" "original running image"
	assert_equals "$NEW_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "original current"
	assert_equals "$OLD_IMAGE" "$(validate_release_env "$PREVIOUS_RELEASE_ENV" | sed -n '1p')" "original previous"
	[[ ! -e "$TRANSITION" && ! -e "$PENDING_MARKER" ]] || fail "manual recovery left a pending transition"
)

test_manual_recovery_retains_backup_when_compensation_fails() (
	local calls=0
	reset_spool
	write_release "$RELEASE_ENV" "$NEW_IMAGE" "$NEW_REVISION"
	write_release "$PREVIOUS_RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	active_image="$NEW_IMAGE"
	rollback_release() {
		calls=$((calls + 1))
		[[ "$calls" != 2 ]] || return 1
		active_image="$(validate_release_env "$1" | sed -n '1p')"
	}
	atomic_install_release() { return 1; }
	if manual_rollback >/dev/null; then fail "failed compensation reported success"; fi
	cleanup
	assert_file "$TRANSITION/old.env"
	assert_file "$TRANSITION/previous.env"
	assert_file "$TRANSITION/restoring"
	assert_file "$PENDING_MARKER"
	[[ ! -s "$PENDING_MARKER" ]] || fail "pending marker leaked release information"
	if manual_rollback >/dev/null; then fail "pending manual rollback was toggled"; fi
	if show_status >/dev/null; then fail "pending state reported healthy"; fi
	main >/dev/null || fail "worker did not finish interrupted restoration"
	assert_equals "$NEW_IMAGE" "$active_image" "manual recovery selected rejected image"
	[[ ! -e "$TRANSITION" && ! -e "$PENDING_MARKER" ]] || fail "manual recovery did not retire journal"
)

test_startup_reconciles_deploy_without_replaying() (
	local interrupted_at="$1" delivery_id="aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
	local candidate="$TEMPORARY_DIRECTORY/recovery-candidate" name="$delivery_id.json"
	reset_spool
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	write_release "$PREVIOUS_RELEASE_ENV" "$NEXT_IMAGE" "$NEXT_REVISION"
	write_release "$candidate" "$NEW_IMAGE" "$NEW_REVISION"
	write_job "$PROCESSING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	current_processing_path="$PROCESSING_DIRECTORY/$name"
	begin_transition "$candidate" "$name" "mysql-id" || fail "could not persist transition"
	cleanup
	assert_file "$PROCESSING_DIRECTORY/$name"
	assert_file "$PENDING_MARKER"
	assert_file "$TRANSITION/old.env"
	active_image="$NEW_IMAGE"
	recreate_app() { fail "recovery replayed a deployment"; }
	verify_runtime() { [[ "$1" == "$active_image" && "$2" == "mysql-id" ]]; }
	case "$interrupted_at" in
		after_rename)
			mv "$PROCESSING_DIRECTORY/$name" "$SUCCEEDED_DIRECTORY/$name"
			write_release "$PREVIOUS_RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
			write_release "$RELEASE_ENV" "$NEW_IMAGE" "$NEW_REVISION" ;;
		between_writes)
			write_release "$PREVIOUS_RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION" ;;
		before_recreate) active_image="$OLD_IMAGE" ;;
		unrelated_runtime)
			active_image="$NEXT_IMAGE"
			if main >/dev/null; then fail "unrelated running image accepted"; fi
			assert_file "$PENDING_MARKER"
			assert_file "$PROCESSING_DIRECTORY/$name"
			assert_equals "$OLD_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "unexpected rotation"
			active_image="$NEW_IMAGE" ;;
		foreign_state)
			write_release "$RELEASE_ENV" "$NEXT_IMAGE" "$NEXT_REVISION"
			if main >/dev/null; then fail "unrelated release metadata overwritten"; fi
			assert_file "$PENDING_MARKER"
			assert_file "$PROCESSING_DIRECTORY/$name"
			assert_equals "$NEXT_IMAGE" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "external state overwritten"
			write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION" ;;
		mysql_changed)
			container_id() { printf 'replacement'; }
			if main >/dev/null; then fail "unrelated database container accepted"; fi
			assert_file "$PENDING_MARKER"
			assert_file "$PROCESSING_DIRECTORY/$name"
			container_id() { printf 'mysql-id'; } ;;
		unhealthy)
			verify_runtime() { return 1; }
			if main >/dev/null; then fail "unhealthy image was promoted"; fi
			assert_file "$PENDING_MARKER"
			assert_file "$PROCESSING_DIRECTORY/$name"
			verify_runtime() { return 0; } ;;
		contended)
			flock_mode=busy
			main >/dev/null || fail "busy domain lock failed"
			assert_file "$PENDING_MARKER"
			assert_file "$PROCESSING_DIRECTORY/$name"
			local code=0
			flock() { [[ "$1" != "-w" ]]; }
			main >/dev/null || code=$?
			assert_equals "75" "$code" "recovery lock did not request a bounded retry"
			assert_file "$PROCESSING_DIRECTORY/$name"
			flock() { return 0; } ;;
		*) fail "unknown interruption point" ;;
	esac
	current_processing_path=""
	main >/dev/null || fail "recovery failed at $interrupted_at"
	if [[ "$interrupted_at" == before_recreate ]]; then
		assert_file "$FAILED_DIRECTORY/$name"
		assert_equals "$NEXT_IMAGE" "$(validate_release_env "$PREVIOUS_RELEASE_ENV" | sed -n '1p')" "previous after interruption"
	else
		assert_file "$SUCCEEDED_DIRECTORY/$name"
		assert_equals "$OLD_IMAGE" "$(validate_release_env "$PREVIOUS_RELEASE_ENV" | sed -n '1p')" "previous after recovery"
	fi
	assert_equals "$active_image" "$(validate_release_env "$RELEASE_ENV" | sed -n '1p')" "current after recovery"
	[[ ! -e "$TRANSITION" && ! -e "$PENDING_MARKER" ]] || fail "startup recovery left a pending transition"
	main >/dev/null || fail "second startup did not converge"
)

test_orphan_requires_running_image_and_never_replays() (
	local delivery_id="bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
	reset_spool
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	write_job "$PROCESSING_DIRECTORY" "$delivery_id" "$OLD_REVISION" "$OLD_IMAGE"
	recreate_app() { fail "orphan was redeployed"; }
	active_image="$NEXT_IMAGE"
	if main >/dev/null; then fail "orphan runtime mismatch ignored"; fi
	assert_file "$PROCESSING_DIRECTORY/$delivery_id.json"
	active_image="$OLD_IMAGE"
	main >/dev/null || fail "already applied orphan not resolved"
	assert_file "$SUCCEEDED_DIRECTORY/$delivery_id.json"
	reset_spool
	write_job "$PROCESSING_DIRECTORY" "$delivery_id" "$NEW_REVISION" "$NEW_IMAGE"
	if main >/dev/null; then fail "unapplied orphan was reported successful"; fi
	assert_file "$FAILED_DIRECTORY/$delivery_id.json"
)

test_same_release_detects_drift() (
	local delivery_id="cccccccc-cccc-4ccc-8ccc-cccccccccccc"
	reset_spool
	write_release "$RELEASE_ENV" "$OLD_IMAGE" "$OLD_REVISION"
	write_job "$INCOMING_DIRECTORY" "$delivery_id" "$OLD_REVISION" "$OLD_IMAGE"
	active_image="$NEW_IMAGE"
	wait_until_not_before() { return 0; }
	if process_job "$INCOMING_DIRECTORY/$delivery_id.json" >/dev/null; then fail "stale release metadata accepted"; fi
	assert_file "$FAILED_DIRECTORY/$delivery_id.json"
)

test_smoke_uses_actual_public_post() (
	local page='{"content":[{"slug":"새글-1"}],"totalElements":3}'
	local detail_status=200 requests="$TEMPORARY_ROOT/smoke-requests"
	curl() {
		printf '%s\n' "${!#}" >> "$requests"
		case "${!#}" in
			*'?page=0&size=1') printf '%s\n200' "$page" ;;
			*'?featured=true&page=0&size=1') printf '200' ;;
			*'/api/posts/%EC%83%88%EA%B8%80-1') printf '%s' "$detail_status" ;;
			*) return 1 ;;
		esac
	}
	verify_public_api || fail "real public post was not selected"
	grep -Fq '/api/posts/%EC%83%88%EA%B8%80-1' "$requests" || fail "slug was not encoded"
	detail_status=404
	if verify_public_api; then fail "detail 404 passed"; fi
	page='{"content":[],"totalElements":0}'
	: > "$requests"
	verify_public_api >/dev/null || fail "empty blog failed"
	[[ "$(wc -l < "$requests")" -eq 2 ]] || fail "empty blog requested a detail"
	for page in '{}' '{"content":[],"totalElements":1}' '{"content":[{"slug":".."}],"totalElements":1}'; do
		if verify_public_api >/dev/null; then fail "invalid public page passed"; fi
	done
)

test_service_security_contract() {
	grep -Fxq 'Wants=houkago-backend-deploy.service' "$PATH_UNIT" || fail "missing startup recovery"
	grep -Fxq 'Restart=on-failure' "$SERVICE_UNIT" || fail "missing crash recovery"
	grep -Fxq 'User=root' "$SERVICE_UNIT" || fail "deploy worker service must own root release state"
	grep -Eq '^UMask=0*077$' "$SERVICE_UNIT" || fail "deploy worker UMask must be restrictive"
	grep -Fq 'ProtectSystem=strict' "$SERVICE_UNIT" || fail "missing systemd filesystem protection"
	grep -Fq '/opt/houkago/locks' "$SERVICE_UNIT" || fail "maintenance lock path is not writable"
	grep -Eq '^ReadWritePaths=.* /opt/houkago/env([[:space:]]|$)' "$SERVICE_UNIT" \
		|| fail "release env directory must be writable for atomic publication"
	grep -Eq '^ReadOnlyPaths=.* /opt/houkago/env/server\.env([[:space:]]|$)' "$SERVICE_UNIT" \
		|| fail "server secrets must remain read-only"
	grep -Eq '^ReadOnlyPaths=.* /opt/houkago/env/backend-deploy-worker\.env([[:space:]]|$)' "$SERVICE_UNIT" \
		|| fail "deploy worker secrets must remain read-only"
	grep -Eq '^ReadOnlyPaths=.* /opt/houkago/ops-state([[:space:]]|$)' "$SERVICE_UNIT" \
		|| fail "Ops release state must remain read-only"
	grep -Eq '^ReadWritePaths=.* /opt/houkago/server/\.git([[:space:]]|$)' "$SERVICE_UNIT" \
		|| fail "server Git metadata must be writable for the migration gate fetch"
	grep -Eq '^ReadOnlyPaths=/opt/houkago/server([[:space:]]|$)' "$SERVICE_UNIT" \
		|| fail "server working tree must remain read-only"
	! grep -Fq 'docker compose down' "$WORKER_SCRIPT" || fail "worker must not stop the full stack"
	grep -Fq -- '--project-name "$COMPOSE_PROJECT_NAME"' "$WORKER_SCRIPT" \
		|| fail "worker must pin the production Compose project name"
	! grep -Eq '(^|[[:space:]])eval([[:space:]]|$)' "$WORKER_SCRIPT" || fail "worker must not eval payload"
}

test_compose_environment_does_not_override_container_paths() (
	local fake_bin="$TEMPORARY_ROOT/compose-bin"
	mkdir -p "$fake_bin"
	cat > "$fake_bin/docker" <<'SH'
#!/bin/sh
test "$1" = compose && test -z "${HOUKAGO_DEPLOY_SPOOL_ROOT+x}${HOUKAGO_OPS_SPOOL_ROOT+x}"
SH
	chmod 0755 "$fake_bin/docker"
	export HOUKAGO_DEPLOY_SPOOL_ROOT="$SPOOL_ROOT_FIXTURE" HOUKAGO_OPS_SPOOL_ROOT="$SPOOL_ROOT_FIXTURE/ops"
	PATH="$fake_bin:$PATH" run_compose_with_release "$RELEASE_ENV" config --quiet \
		|| fail "Compose inherited the host spool path"
)

test_compose_resolution_requires_shared_asset_sync_image() (
	local asset_image="$NEW_IMAGE" ops_root="/jobs/ops" protected=true
	run_compose_with_release() {
		[[ " $* " == *" --profile sync --profile asset-sync config --format json "* ]] \
			|| fail "Compose resolution did not include both one-shot profiles"
		python3 -I - "$NEW_IMAGE" "$asset_image" "$ops_root" "$protected" <<'PY'
import json
import sys
_, image, asset, ops, protected = sys.argv
app = {"image": image, "environment": {"HOUKAGO_DEPLOY_SPOOL_ROOT": "/jobs", "HOUKAGO_OPS_SPOOL_ROOT": ops},
       "volumes": [{"target": "/jobs"}] + [
           {"target": root + "/" + state, "read_only": protected == "true"}
           for root in ("/jobs", ops) for state in ("processing", "succeeded", "failed")]}
print(json.dumps({"services": {"app": app, "sync": {"image": image}, "asset-sync": {"image": asset}}}))
PY
	}

	verify_compose_resolution "$RELEASE_ENV" "$NEW_IMAGE" \
		|| fail "matching app/sync/asset-sync images were rejected"
	asset_image="$OLD_IMAGE"
	if verify_compose_resolution "$RELEASE_ENV" "$NEW_IMAGE"; then
		fail "mismatched asset-sync image was accepted"
	fi
	asset_image="$NEW_IMAGE"
	ops_root="/unrelated/ops"
	if verify_compose_resolution "$RELEASE_ENV" "$NEW_IMAGE" 2>/dev/null; then
		fail "split app and ops spool roots were accepted"
	fi
	ops_root="/jobs/ops"
	protected=false
	if verify_compose_resolution "$RELEASE_ENV" "$NEW_IMAGE" 2>/dev/null; then
		fail "writable worker state mounts were accepted"
	fi
)

test_cross_release_classifier_contract() (
	local remote="${TEMPORARY_ROOT}/compatibility-remote.git"
	local base control target_app mixed target_block unknown target_unknown local_target
	local classifier_source="${SCRIPT_DIRECTORY}/../ci/classify_backend_changes.py"

	rm -rf -- "$SERVER_ROOT"
	git init -q -b main "$SERVER_ROOT"
	git -C "$SERVER_ROOT" config user.name "Deploy Worker Test"
	git -C "$SERVER_ROOT" config user.email "deploy-worker@example.invalid"
	mkdir -p "${SERVER_ROOT}/ops/ci"
	cp -- "$classifier_source" "${SERVER_ROOT}/ops/ci/classify_backend_changes.py"
	printf 'services: {}\n' > "${SERVER_ROOT}/compose.prod.yml"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm base
	base="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	git init -q --bare "$remote"
	git -C "$SERVER_ROOT" remote add origin "$remote"
	git -C "$SERVER_ROOT" push -q -u origin main

	mkdir -p "${SERVER_ROOT}/.github/workflows"
	printf 'name: policy\n' > "${SERVER_ROOT}/.github/workflows/policy.yml"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm control
	control="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	mkdir -p "${SERVER_ROOT}/src/main/java/example"
	printf 'class App {}\n' > "${SERVER_ROOT}/src/main/java/example/App.java"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm app
	target_app="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	git -C "$SERVER_ROOT" push -q origin main
	git -C "$SERVER_ROOT" fetch -q origin main
	verify_cross_release_compatibility "$base" "$target_app" \
		|| fail "historical control-plane blocked App progression"

	printf 'services: {app: {}}\n' > "${SERVER_ROOT}/compose.prod.yml"
	printf 'class App { int version = 2; }\n' > "${SERVER_ROOT}/src/main/java/example/App.java"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm mixed
	mixed="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	printf 'class App { int version = 3; }\n' > "${SERVER_ROOT}/src/main/java/example/App.java"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm app-follow-up
	target_block="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	git -C "$SERVER_ROOT" push -q origin main
	git -C "$SERVER_ROOT" fetch -q origin main
	if verify_cross_release_compatibility "$target_app" "$target_block" >/dev/null; then
		fail "cumulative mixed Ops change was allowed"
	fi

	mkdir -p "${SERVER_ROOT}/unclassified"
	printf 'unknown\n' > "${SERVER_ROOT}/unclassified/runtime.conf"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm unknown
	unknown="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	printf 'class App { int version = 4; }\n' > "${SERVER_ROOT}/src/main/java/example/App.java"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm app-after-unknown
	target_unknown="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	git -C "$SERVER_ROOT" push -q origin main
	git -C "$SERVER_ROOT" fetch -q origin main
	if verify_cross_release_compatibility "$target_block" "$target_unknown" >/dev/null; then
		fail "current-taxonomy unknown path was allowed"
	fi
	if verify_cross_release_compatibility "$(printf 'f%.0s' {1..40})" "$target_unknown" >/dev/null 2>&1; then
		fail "missing opposite revision was allowed"
	fi
	if verify_cross_release_compatibility "$target_unknown" "$target_block" >/dev/null 2>&1; then
		fail "non-ancestor opposite revision was allowed"
	fi

	printf 'class App { int version = 5; }\n' > "${SERVER_ROOT}/src/main/java/example/App.java"
	git -C "$SERVER_ROOT" add .
	git -C "$SERVER_ROOT" commit -qm non-main-app
	local_target="$(git -C "$SERVER_ROOT" rev-parse HEAD)"
	if verify_cross_release_compatibility "$target_unknown" "$local_target" >/dev/null 2>&1; then
		fail "non-main target revision was allowed"
	fi

	[[ -n "$control" && -n "$mixed" && -n "$unknown" ]] || fail "compatibility fixture revisions missing"
)

test_private_workspace
test_job_validation
test_successful_deploy_and_response_grace_order
test_same_release_is_noop
test_migration_gate_is_fail_closed
test_health_failure_rolls_back_without_changing_release
test_compatibility_block_has_no_deployment_side_effect
test_invalid_ops_state_has_no_deployment_side_effect
test_ops_state_validation_contract
test_release_state_failure_restores_app_and_state
test_maintenance_lock_contention_keeps_job_queued
test_cleanup_recovers_processing_job
test_main_drains_multiple_jobs_in_order
test_manual_rollback_swaps_release_state
test_manual_rollback_recovers_state_write_failure 1
test_manual_rollback_recovers_state_write_failure 2
test_manual_recovery_retains_backup_when_compensation_fails
for interrupted_at in before_recreate between_writes after_rename unrelated_runtime foreign_state mysql_changed unhealthy contended; do
	test_startup_reconciles_deploy_without_replaying "$interrupted_at"
done
test_orphan_requires_running_image_and_never_replays
test_same_release_detects_drift
test_smoke_uses_actual_public_post
test_service_security_contract
test_compose_environment_does_not_override_container_paths
test_compose_resolution_requires_shared_asset_sync_image
test_cross_release_classifier_contract

printf 'All backend deploy worker tests passed.\n'
