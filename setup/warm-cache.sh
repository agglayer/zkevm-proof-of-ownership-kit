#!/bin/bash
# Polygon side: fills Anvil's fork cache with every account of an Anvil state dump, so that a fork
# loading that state (setup/fork.sh LOAD_STATE, as submission/verify.sh does) comes up in seconds
# instead of hours.
#
# Why: when Anvil loads a state on top of a fork, it fetches each of its accounts from the RPC
# (3 requests per account, ~12 accounts/s on the zkEVM RPC) unless the account is in its fork
# cache (~/.foundry/cache/rpc/<chain id>/<fork block>/storage.json). The zkEVM exit state has ~700k
# accounts: ~16 h cold, ~20 s warm. Run this once per machine; a later state that only adds accounts
# loads the new ones from the RPC (a few seconds for one case).
#
# How: starts the fork (setup/fork.sh, no state, cache folder mounted read-write), asks it for the
# balance of every account of the state (JSON-RPC batches, in parallel), then stops it: Anvil writes
# the cache when it stops. setup/fork.sh mounts the cache read-only on every other run, because
# Anvil, when it stops, replaces the cache with only what that run fetched.
#
# Usage: setup/warm-cache.sh <anvil-state.json>
#   Env: L2_RPC_URL, FORK_BLOCK, ANVIL_IMAGE (as setup/fork.sh), FORK_CACHE (the cache file to
#   write, named storage.json, default ~/.foundry/cache/rpc/<chain id>/<fork block>/storage.json), WARM_PORT (default
#   8645), WARM_PARALLEL (concurrent batches, default 32), WARM_BATCH (accounts per batch, default
#   50).
# Requires: docker, curl, jq, grep, split, xargs. Takes ~30 min for ~700k accounts.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for bin in docker curl jq; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "Error: '$bin' not found in \$PATH." >&2
        exit 1
    fi
done
die() { echo "Error: $*" >&2; exit 1; }

state="${1:-}"
[ -n "${state}" ] && [ -f "${state}" ] || die "usage: $0 <anvil-state.json>"
port="${WARM_PORT:-8645}"
parallel="${WARM_PARALLEL:-32}"
batch="${WARM_BATCH:-50}"
for v in "${port}" "${parallel}" "${batch}"; do
    [[ "${v}" =~ ^[0-9]{1,6}$ ]] || die "WARM_PORT, WARM_PARALLEL and WARM_BATCH must be numbers."
done
url="http://127.0.0.1:${port}"

work="$(mktemp -d)"
fork_pid=""
cleanup() {
    if [ -n "${fork_pid}" ] && kill -0 "${fork_pid}" 2>/dev/null; then
        kill "${fork_pid}" 2>/dev/null || true
        wait "${fork_pid}" 2>/dev/null || true
    fi
    rm -rf "${work}"
}
trap cleanup EXIT

# Account addresses of the dump: the keys of "accounts" ("0x<40 hex>": {...), compact or
# pretty-printed. Storage keys are 64 hex digits and no other 40-hex string is followed by an
# object, so nothing else matches. grep, not jq: a dump can be several GB.
echo "Reading the accounts of ${state} ..."
grep -oE '"0x[0-9a-fA-F]{40}"[[:space:]]*:[[:space:]]*\{' "${state}" | cut -c2-43 | sort -u >"${work}/accounts"
total="$(wc -l <"${work}/accounts" | tr -d ' ')"
[ "${total}" -gt 0 ] || die "no account found in ${state}: is it an Anvil state dump?"
echo "${total} accounts."

curl -s -m 2 -X POST "${url}" -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' >/dev/null 2>&1 \
    && die "something already answers at ${url}: stop it, or set WARM_PORT."

echo "Starting the fork on port ${port} with its cache folder writable (log: ${work}/fork.log) ..."
LOAD_STATE='' FORK_CACHE_WRITE=1 ANVIL_PORT="${port}" FORK_LOG="${work}/fork.log" "${repo_root}/setup/fork.sh" >/dev/null 2>&1 &
fork_pid=$!
wait_s=0
until curl -s -m 2 -X POST "${url}" -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null | grep -q result; do
    wait_s=$((wait_s + 1))
    if ! kill -0 "${fork_pid}" 2>/dev/null || [ "${wait_s}" -ge 300 ]; then
        tail -n 20 "${work}/fork.log" >&2 2>/dev/null || true
        die "the fork did not come up."
    fi
    sleep 1
done
cache_line="$(grep '^Fork cache: ' "${work}/fork.log" | tail -n 1 || true)"
echo "${cache_line}"
case "${cache_line}" in *read-write*) ;; *) die "the fork did not mount its cache folder read-write." ;; esac
cache_dir="${cache_line#Fork cache: }"
cache_dir="${cache_dir%% (*}"
# Anvil runs as the image's user (uid 1000), which may not own the host folder (a Linux host user
# with another uid): check it can write there now, not after the long fetch.
cache_in="${cache_line#*, at }"
cache_in="${cache_in%% in the container*}"
docker exec "zkevm-shadow-fork-${port}" sh -c 'touch "$1/.write-test" && rm -f "$1/.write-test"' sh "${cache_in}" 2>/dev/null \
    || die "Anvil (container user $(docker exec "zkevm-shadow-fork-${port}" id -u 2>/dev/null || echo '?')) cannot write to ${cache_dir}: make that folder writable for it (e.g. chmod o+w, or chown to that uid)."

# One file per batch; each becomes one JSON-RPC batch of eth_getBalance calls (answer: <batch>.out).
mkdir "${work}/batches"
split -a 5 -l "${batch}" "${work}/accounts" "${work}/batches/b."
find "${work}/batches" -name 'b.*' >"${work}/batch-list"
batches="$(wc -l <"${work}/batch-list" | tr -d ' ')"
echo "Fetching ${total} accounts through the fork (${batches} batches of ${batch}, ${parallel} at a time) ..."
t0="$(date +%s)"
# shellcheck disable=SC2016
tr '\n' '\0' <"${work}/batch-list" | xargs -0 -P "${parallel}" -n 1 sh -c '
    # Up to 5 tries: under load the RPC behind the fork fails some accounts now and then.
    try=1
    while :; do
        awk '"'"'BEGIN { printf "[" } { printf "%s{\"jsonrpc\":\"2.0\",\"id\":%d,\"method\":\"eth_getBalance\",\"params\":[\"%s\",\"latest\"]}", (NR > 1 ? "," : ""), NR, $0 } END { printf "]" }'"'"' "$1" \
            | curl -sS --fail -m 900 -X POST "$0" -H "Content-Type: application/json" --data-binary @- -o "$1.out" \
            && ! grep -q "\"error\"" "$1.out" && break
        if [ "${try}" -ge 5 ]; then
            echo "Error: batch $1 failed 5 times: $(head -c 300 "$1.out" 2>/dev/null)" >&2
            exit 255
        fi
        sleep $((try * 2))
        try=$((try + 1))
    done
    printf "."
' "${url}" || die "fetching the accounts failed (see above)."
echo
echo "Fetched in $(($(date +%s) - t0)) s. Stopping the fork (Anvil writes the cache) ..."
kill "${fork_pid}"
wait "${fork_pid}" 2>/dev/null || true
fork_pid=""

cache="${cache_dir}/storage.json"
[ -s "${cache}" ] || die "Anvil did not write ${cache}."
cached="$(jq '.accounts | length' "${cache}")"
echo "Cache ${cache}: ${cached} accounts ($(wc -c <"${cache}" | tr -d ' ') bytes)."
[ "${cached}" -ge "${total}" ] || die "the cache has fewer accounts (${cached}) than the state (${total})."
echo "Done: a fork loading ${state##*/} (or a later state with the same accounts) now starts from this cache."
