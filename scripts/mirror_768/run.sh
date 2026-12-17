#!/usr/bin/env bash
# Run against a local precompiled image. No host data mounts or published ports.
set -euo pipefail
image=${1:?usage: scripts/mirror_768/run.sh PREBUILT_IMAGE}
idle=${IDLE_SECONDS:-10}
[[ "$idle" =~ ^(0|[1-9][0-9]{0,4})$ ]] || { echo "Invalid IDLE_SECONDS" >&2; exit 2; }
image_id=$(docker image inspect --format '{{.Id}}' "$image")
run_id=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
cookie=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
network="concord-test-$run_id"
nodes=()
cleanup() {
  for id in "${nodes[@]}"; do
    docker logs "$id" || true
    docker inspect --format '{{.Name}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' "$id" || true
    docker rm -fv "$id" >/dev/null || true
  done
  docker network rm "$network" >/dev/null || true
}
echo "run=$run_id image=$image_id idle_seconds=$idle start=$(date -u +%FT%TZ)"
docker network create --internal "$network" >/dev/null
trap cleanup EXIT
for role in a b; do
  id=$(docker create --name "$network-$role" --network "$network" \
    --hostname "mirror-$role" --network-alias "mirror-$role.test" --cgroupns private \
    --memory 768m --memory-swap 768m --cap-drop ALL --security-opt no-new-privileges \
    -e "MIRROR_TEST_RUN=$run_id" -e "IDLE_SECONDS=$idle" \
    -e 'ERL_FLAGS=+S 2:2 +SDcpu 1 +SDio 1' --entrypoint elixir "$image_id" \
    --name "$role@mirror-$role.test" --cookie "$cookie" -pa '_build/test/lib/*/ebin' scripts/mirror_768/check.exs)
  nodes+=("$id")
done
for phase in workload cold; do
  echo "phase=$phase start=$(date -u +%FT%TZ)"
  docker start "${nodes[@]}" >/dev/null
  results=$(timeout "$((600 + idle))" docker wait "${nodes[@]}")
  [[ "$results" == $'0\n0' ]]
  for id in "${nodes[@]}"; do
    [[ $(docker inspect --format '{{.State.OOMKilled}}' "$id") == false ]]
    docker logs "$id" | grep -F "PASS $phase " >/dev/null
  done
done
echo "PASS both phases end=$(date -u +%FT%TZ)"
