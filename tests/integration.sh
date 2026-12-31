#!/usr/bin/env bash
# Docker behaviour of a real CI machine on OrbStack. Needs `ci-runner install`.
# Does not contact GitHub.
#
# The engine is shared with local development, so this script never prunes and
# deletes only objects it created itself, by name or by its machine's label.
# Bulk deletion is covered by tests/test_gateway.py against a fake engine.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
for lib in common config github machine; do . "$ROOT/lib/$lib.sh"; done

M=ci-runner-selftest
DEV=ci-runner-selftest-dev
failed=0
cleanup() {
  machine_delete "$M"
  engine rm -f "$DEV" >/dev/null 2>&1
  engine volume rm "$DEV" >/dev/null 2>&1
}
trap cleanup EXIT

t() { # t DESCRIPTION SCRIPT   (runs in the machine as the runner user)
  local out
  if out=$(printf 'set -e\ncd ~\nfails() { if "$@"; then return 1; fi; }\n%s\n' "$2" | machine_runner "$M" timeout 90 bash 2>&1); then
    ok "$1"
  else
    fail "$1"; printf '%s\n' "$out" | tail -8 | sed 's/^/    /'; failed=1
  fi
}

orb clone "$BASE_MACHINE" "$M" >/dev/null || die "Run ci-runner install first."
gateway_start
machine_start "$M"
machine_wait_docker "$M" || die "Docker is not reachable; see: docker logs $GATEWAY"

# Stands for a container and volume of local development.
engine volume create "$DEV" >/dev/null
engine run -d --name "$DEV" -v "$DEV:/data" -p 127.0.0.1:18432:80 nginx:alpine >/dev/null

# Read-only gate: without a working filter, nothing below may run.
t "development objects are invisible; the machine knows its own name" "
  [ -z \"\$(docker ps -aq)\$(docker volume ls -q)\$(docker network ls -q)\" ]
  fails docker inspect $DEV; fails docker volume inspect $DEV
  [ \"\$(hostname)\" = $M ]"
[ "$failed" = 0 ] || die "The gateway does not hide foreign objects. Stopping here."

t "macOS files and commands are not reachable" \
  '[ ! -e /Users ] && [ ! -e /mnt/mac ] && fails mac true'
t "services on the Mac are not reachable" \
  'fails curl -s -m 3 http://host.orb.internal:18432'
t "no Docker engine is installed in the machine" 'fails command -v dockerd'
t "a development volume cannot be mounted" "fails docker run --rm -v $DEV:/x alpine true"
t "a port used by development can be published, immediately reachable on localhost" '
  docker run -d --name cir-web -p 18432:80 nginx:alpine
  curl -fsS --retry 5 --retry-all-errors --retry-delay 1 http://localhost:18432 | grep -q nginx
  curl -fsS "http://$(docker port cir-web 80 | head -1)" | grep -q nginx
  docker rm -f cir-web; sleep 1; fails curl -s -m 2 http://localhost:18432'
t "bind mounts, exit codes, stdin and docker cp" '
  mkdir -p w && echo hi > w/f
  [ "$(docker run --rm -v "$PWD/w:/w" alpine cat /w/f)" = hi ]
  docker run --rm -v "$PWD/w:/w" alpine sh -c "echo out > /w/o" && [ "$(cat w/o)" = out ]
  d=$(mktemp -d) && echo tmp > $d/f && [ "$(docker run --rm -v $d:/d alpine cat /d/f)" = tmp ]
  code=0; docker run --rm alpine sh -c "exit 7" || code=$?; [ $code = 7 ]
  [ "$(echo piped | docker run --rm -i alpine cat)" = piped ]
  docker create --name cir-cp alpine true && docker cp w/f cir-cp:/f && docker cp cir-cp:/f w/g
  grep -q hi w/g && docker rm cir-cp'
t "the Docker socket works inside a container, still limited" '
  docker run --rm -v /var/run/docker.sock:/var/run/docker.sock docker:cli docker ps -a --format "{{.Names}}" > names
  [ "$(wc -l < names)" -eq 1 ]'
t "Compose: health checks, service network, named volume, down -v" '
  export COMPOSE_PROJECT_NAME=ci-runner-selftest
  mkdir -p app && cd app && cat > compose.yaml <<YAML
services:
  db:
    image: postgres:17-alpine
    environment: { POSTGRES_PASSWORD: test }
    ports: ["5432:5432"]
    volumes: ["data:/var/lib/postgresql/data"]
    healthcheck: { test: ["CMD", "pg_isready", "-U", "postgres"], interval: 1s, retries: 40 }
  client:
    image: postgres:17-alpine
    environment: { PGPASSWORD: test }
    command: psql -h db -U postgres -c "select 1"
    depends_on: { db: { condition: service_healthy } }
volumes: { data: {} }
YAML
  docker compose up -d --wait db && docker compose run --rm client
  python3 -c "import socket; s = socket.create_connection((\"localhost\", 5432)); s.sendall(bytes([0,0,0,8,4,210,22,47])); assert s.recv(1) in b\"SN\""
  docker compose down -v'
t "multi-platform build, default builder" '
  mkdir -p b && printf "FROM alpine\nRUN uname -m > /arch\n" > b/Dockerfile
  docker buildx build --platform linux/amd64,linux/arm64 -o type=oci,dest=b/o.tar b && [ -s b/o.tar ]'
t "multi-platform build, docker-container builder (setup-buildx-action)" '
  docker buildx create --name cir-bx --driver docker-container --use
  docker buildx build --platform linux/amd64,linux/arm64 -o type=oci,dest=b/o2.tar b && [ -s b/o2.tar ]
  docker buildx rm cir-bx'
t "both architectures run" \
  '[ "$(docker run --rm --platform linux/amd64 alpine uname -m)" = x86_64 ]
   [ "$(docker run --rm --platform linux/arm64 alpine uname -m)" = aarch64 ]'
t "cleanup after an interrupted job" '
  docker volume create cir-left; docker network create cir-left
  docker run -d --name cir-left --network cir-left -v cir-left:/x -v /anon alpine sleep 600
  mkdir -p ~/.ssh ~/.docker; echo key > ~/.ssh/id; echo "{}" > ~/.docker/config.json
  /opt/ci-runner/clean.sh job
  [ -z "$(docker ps -aq)$(docker volume ls -q)$(docker network ls -q)" ]
  [ ! -e ~/.ssh ] && [ ! -e ~/.docker ]'

if engine inspect "$DEV" >/dev/null && engine volume inspect "$DEV" >/dev/null; then
  ok "development objects survived"
else
  fail "development objects are gone"; failed=1
fi
if orb stop "$M" >/dev/null && orb start "$M" >/dev/null && machine_wait_docker "$M"; then
  ok "Docker comes back after a machine restart"
else
  fail "Docker is unreachable after a machine restart"; failed=1
fi

[ "$failed" = 0 ] || die "Some checks failed."
ok "All checks passed."
