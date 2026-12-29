#!/usr/bin/env bash
# Run from a compiled umbrella. Only --local skips the systemd/cgroup gate.
set -euo pipefail
mode=limited
rows=285840
ebin='_build/test/lib/*/ebin'
if (( $# )); then
  [[ $1 == --local && $# == 2 && $2 =~ ^[1-9][0-9]{2,5}$ && $2 -gt 200 ]] || {
    echo 'usage: bash scripts/mirror_768/pair.sh [--local ROWS_GT_200]' >&2
    exit 2
  }
  mode=local
  rows=$2
  ebin=${MIRROR_PAIR_EBIN:-$ebin}
  echo 'LOCAL diagnostic only, no cgroup acceptance'
fi

umask 077
root=$(mktemp -d "${RUNNER_TEMP:-/tmp}/concord-pair.XXXXXXXXXXXX")
run=${root##*.}
cookie=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
epmd_port=$(shuf -i 20000-49999 -n 1)
workers=()
units=()
cleanup() {
  for pid in "${workers[@]}"; do kill "$pid" 2>/dev/null || true; done
  for unit in "${units[@]}"; do sudo systemctl stop "$unit" 2>/dev/null || true; done
  if [[ -n ${epmd_pid:-} ]]; then kill "$epmd_pid" 2>/dev/null || true; fi
  rm -rf -- "$root"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
epmd -address 127.0.0.1 -port "$epmd_port" >"$root/epmd.log" 2>&1 &
epmd_pid=$!
sleep 0.3
kill -0 "$epmd_pid"

start_node() {
  local phase=$1 role=$2 unit="mirror-$run-$1-$2"
  local -a runner=(timeout --kill-after=10s 900s)
  if [[ $mode == limited ]]; then
    units+=("$unit")
    runner=(sudo systemd-run --unit="$unit" --wait --pipe --collect --working-directory="$PWD"
      --uid="$(id -u)" --gid="$(id -g)" --property=RuntimeMaxSec=900
      --property=MemoryMax=768M --property=MemorySwapMax=0)
  fi

  "${runner[@]}" /usr/bin/env -i LANG=C.UTF-8 "PATH=$PATH" "HOME=$root/$role" "ERL_EPMD_PORT=$epmd_port" \
    "ERL_CRASH_DUMP=$root/$role.dump" 'ERL_FLAGS=+S 2:2 +SDcpu 1 +SDio 1 +MMmcs 0' \
    "$(command -v elixir)" --erl '-start_epmd false -kernel inet_dist_use_interface {127,0,0,1}' \
    --name "${role}_$run@127.0.0.1" --cookie "$cookie" -pa "$ebin" \
    scripts/mirror_768/pair.exs "$root" "$role" "$phase" "$rows" "$mode" </dev/null &
  workers+=("$!")
}

mkdir "$root/a" "$root/b"
for phase in write cold; do
  echo "phase=$phase mode=$mode rows=$rows start=$(date -u +%FT%TZ)"
  start_node "$phase" a
  start_node "$phase" b
  wait -n -p finished "${workers[@]}"
  for pid in "${workers[@]}"; do
    if [[ $pid != "$finished" ]]; then wait "$pid"; fi
  done
  workers=()
  units=()
  [[ -f "$root/$phase-a.pass" && -f "$root/$phase-b.pass" ]]
done
echo "PASS pair mode=$mode rows=$rows end=$(date -u +%FT%TZ)"
