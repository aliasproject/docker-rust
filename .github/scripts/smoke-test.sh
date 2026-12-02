#!/usr/bin/env bash
# Boots the Laravel for Rust dev image the way Ingot runs it and checks it
# does what the README promises, so a broken image never gets a tag. Run by
# build.yml on each architecture's own runner; also runnable by hand:
#
#   .github/scripts/smoke-test.sh <image>
#   .github/scripts/smoke-test.sh laravel-rust:test
#
# It makes a new app with `laravel new --rust` inside the image, then:
#   - runs `laravel migrate` on its own (no npm install for that);
#   - runs the image's default `laravel dev` and waits for /up to answer 200
#     (node_modules is installed first, by the entrypoint);
#   - checks the files it wrote belong to the calling user;
#   - edits src/ and waits for the server to restart;
#   - checks `docker stop` is prompt.
# Needs network access (crates.io, npm, the starter app) and Docker. Leaves
# nothing behind: containers, network, volumes and the app folder are
# removed on exit.
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <image>" >&2
    exit 2
fi
image=$1

# Seconds to wait for each step. The first compile of a new app is cold in
# CI; the defaults leave plenty of room on a GitHub-hosted runner.
up_timeout=${SMOKE_UP_TIMEOUT:-900}
restart_timeout=${SMOKE_RESTART_TIMEOUT:-300}

# Logs are read into a variable before searching: with pipefail,
# `docker logs | grep -q` fails whenever grep exits at its first match
# before docker logs has finished writing.
logs() { docker logs "$@" "$prefix-app" 2>&1 || true; }

fail() { echo "SMOKE TEST FAILED ($image): $*" >&2; exit 1; }
step() { echo "--- $*"; }

prefix="laravel-rust-smoke-$$"
work=$(mktemp -d)
uid=$(id -u)

cleanup() {
    docker rm -f "$prefix-app" "$prefix-db" >/dev/null 2>&1 || true
    docker network rm "$prefix" >/dev/null 2>&1 || true
    for v in registry git build; do
        docker volume rm "$prefix-cargo-$v" >/dev/null 2>&1 || true
    done
    # The app's files belong to $uid, but a failed run can leave some that
    # don't; remove them as root from inside a container to be sure.
    docker run --rm --user 0 -v "$work:/w" --entrypoint sh "$image" -c 'rm -rf /w/* /w/.[!.]*' >/dev/null 2>&1 || true
    rm -rf "$work" || true
}
trap cleanup EXIT

step "toolchain"
docker run --rm --entrypoint sh "$image" -c '
    set -e
    cargo --version; rustc --version; cargo fmt --version; cargo clippy --version
    node --version; npm --version
    laravel --version
    command -v tini
' || fail "a tool is missing or doesn't run"
image_uid=$(docker run --rm --entrypoint id "$image" -u) || fail "id did not run"
[ "$image_uid" != 0 ] || fail "runs as root by default"

step "services"
docker network create "$prefix" >/dev/null
docker run -d --name "$prefix-db" --network "$prefix" \
    -e POSTGRES_USER=app -e POSTGRES_PASSWORD=app -e POSTGRES_DB=app \
    postgres:17-alpine >/dev/null
for v in registry git build; do
    docker volume create "$prefix-cargo-$v" >/dev/null
done
volumes=(
    -v "$prefix-cargo-registry:/usr/local/cargo/registry"
    -v "$prefix-cargo-git:/usr/local/cargo/git"
    -v "$prefix-cargo-build:/usr/local/cargo/build"
)
env=(
    -e APP_URL=https://example-app.test
    -e DATABASE_URL="postgres://app:app@$prefix-db/app"
)

# The calling user's UID in group 0, as Ingot runs it. On a GitHub runner
# that UID is 1001, not the image's default 1000, which is the point: the
# cache folders and HOME must work for any UID in group 0.
step "laravel new (as $uid:0)"
docker run --rm --user "$uid:0" -v "$work:/work" -w /work "${volumes[@]}" \
    "$image" laravel new example-app --rust </dev/null \
    || fail "laravel new failed"
app="$work/example-app"
[ -f "$app/Cargo.toml" ] || fail "laravel new made no Cargo.toml"
[ -f "$app/package.json" ] || fail "laravel new made no package.json"
# A cloned project arrives without node_modules; start from that.
rm -rf "$app/node_modules"

# Over TCP, as the app connects: during its first start the image runs
# a temporary server on the Unix socket only.
step "waiting for Postgres"
for _ in $(seq 1 60); do
    docker exec "$prefix-db" pg_isready -h 127.0.0.1 -q -U app -d app 2>/dev/null && break
    sleep 1
done
docker exec "$prefix-db" pg_isready -h 127.0.0.1 -q -U app -d app || fail "Postgres didn't start"

step "laravel migrate without laravel dev"
docker run --rm --user "$uid:0" --network "$prefix" -v "$app:/app" \
    "${volumes[@]}" "${env[@]}" "$image" laravel migrate --force \
    || fail "laravel migrate failed"
[ ! -e "$app/node_modules" ] || fail "laravel migrate installed node_modules"

step "laravel dev"
docker run -d --name "$prefix-app" --user "$uid:0" --network "$prefix" \
    -p 127.0.0.1::80 -v "$app:/app" "${volumes[@]}" "${env[@]}" "$image" >/dev/null
port=$(docker port "$prefix-app" 80/tcp | head -n1 | sed 's/.*://')
url="http://127.0.0.1:$port/up"

wait_up() {
    local timeout=$1 start code
    start=$(date +%s)
    while :; do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" || true)
        [ "$code" = 200 ] && return 0
        [ -n "$(docker ps -q -f "name=^$prefix-app\$")" ] || return 1
        [ $(( $(date +%s) - start )) -lt "$timeout" ] || return 1
        sleep 5
    done
}

start=$(date +%s)
if ! wait_up "$up_timeout"; then
    docker logs --tail 60 "$prefix-app" >&2 || true
    fail "/up did not answer 200 within ${up_timeout}s"
fi
echo "/up answered 200 after $(( $(date +%s) - start ))s"

[[ "$(logs)" == *"docker-entrypoint: node_modules isn't installed"* ]] \
    || fail "the entrypoint didn't install node_modules"
for path in target node_modules; do
    owner=$(stat -c %u "$app/$path") || fail "$path is missing"
    [ "$owner" = "$uid" ] || fail "$path belongs to UID $owner, not $uid"
done

step "restart on an edit to src/"
main=$(grep -rl 'fn main' "$app/src" | head -n1)
[ -n "$main" ] || fail "no fn main in src/"
since=$(date +%s)
echo "// smoke test edit" >>"$main"
start=$(date +%s)
restarted=
while [ $(( $(date +%s) - start )) -lt "$restart_timeout" ]; do
    # The old server keeps answering /up until nodemon has killed it, so
    # wait for cargo to finish the new build after the restart too.
    recent=$(logs --since "$since")
    if [[ "$recent" == *'restarting due to changes'* && "${recent#*restarting due to changes}" == *Finished* ]]; then
        restarted=1
        break
    fi
    sleep 2
done
if [ -z "$restarted" ]; then
    docker logs --tail 40 "$prefix-app" >&2 || true
    fail "the server didn't restart within ${restart_timeout}s of an edit"
fi
if ! wait_up "$restart_timeout"; then
    docker logs --tail 40 "$prefix-app" >&2 || true
    fail "/up did not answer 200 again after the restart"
fi
echo "restarted after $(( $(date +%s) - start ))s"

step "docker stop"
start=$(date +%s)
docker stop "$prefix-app" >/dev/null
took=$(( $(date +%s) - start ))
# docker stop's own timeout is 10s; reaching it means the signal didn't get
# through and the processes were killed.
[ "$took" -lt 5 ] || fail "docker stop took ${took}s"
echo "stopped in about ${took}s"

echo "smoke test passed: $image"
