#!/bin/bash
# Spins up an Anvil shadow-fork of Polygon zkEVM mainnet, pinned to the exact block the
# chain halted at, after confirming that block is indeed the network's latest published
# block (i.e. nothing has been produced since — you are forking the real halt state,
# not an arbitrary block).
#
# Requires: docker (with its daemon running), curl, jq. Anvil itself runs from the official
# Foundry image, so it does not need to be installed. The rest of the kit does need `cast`
# (Foundry toolchain, https://getfoundry.sh); this script only warns if it is missing.
#
# Env overrides (see .env.example):
#   L2_RPC_URL   L2 JSON-RPC endpoint to fork from (default: the official public RPC,
#                https://zkevm-rpc.com/). The state the fork serves is whatever the RPC says, so
#                a submission must be made from the official one: submission/prepare-submission.sh
#                and verify-submission.sh refuse any other value (and FORK_BLOCK) unless
#                --allow-test-fork, and then the package is not valid. The log is not masked: it
#                prints the URL, which is why it must be the public one.
#   ANVIL_PORT   Local port Anvil listens on (default: 8545)
#   BLOCK_TIME   Anvil --block-time in seconds. 0 (the default) is auto-mine: every transaction is
#                mined at once, in its own block, and no empty block is ever mined. Anvil keeps a
#                full copy of the state for every block it mines (~0.4 GB each once a large
#                LOAD_STATE is loaded), so interval mining (N > 0, which also mines empty blocks every
#                N seconds) costs memory for nothing on a long run.
#   ANVIL_IMAGE  Foundry Docker image Anvil runs from (default: ghcr.io/foundry-rs/foundry:v1.5.1)
#   FORK_LOG     File the full output (this script's and Anvil's) is saved to, on top of
#                being shown on screen (default: fork.log next to this script). It is
#                overwritten on every start. Submit it with your case.
#   FORK_BLOCK   FOR TESTING ONLY. Block to fork at (default: the network's halt block,
#                33391890). It must still equal the RPC's latest block, so point
#                L2_RPC_URL at a test node whose head is that block. A non-default value
#                is flagged with a warning in the output, so it is visible in fork.log.
#                (see L2_RPC_URL; the log of a test fork may contain your RPC URL: do not send it).
#   LOAD_STATE   Polygon side (submission/verify.sh): an Anvil state dump (JSON, as written by
#                anvil --dump-state / anvil_dumpState) loaded on top of the fork, e.g. the state
#                after the recoveries already processed. Submitters do not set it.
#   FORK_CACHE   Polygon side: Anvil's fork cache file for this fork (default:
#                ~/.foundry/cache/rpc/<chain id>/<fork block>/storage.json, if it exists; with
#                FORK_CACHE_WRITE its file name must be storage.json). It is
#                mounted read-only into the container. Loading a LOAD_STATE makes Anvil fetch every
#                account of it from the RPC (3 requests each) unless it is in this cache, so a large
#                state (the zkEVM exit state has ~700k accounts) only loads in seconds with a warm
#                cache: fill it once with setup/warm-cache.sh <state>. Read-only because Anvil,
#                when it stops, replaces the cache with only what that run fetched.
#   FORK_CACHE_WRITE  Set to 1 by setup/warm-cache.sh only: mount the cache's folder read-write,
#                so Anvil writes the cache when it stops.
set -euo pipefail

L2_RPC_URL="${L2_RPC_URL:-https://zkevm-rpc.com/}"
ANVIL_PORT="${ANVIL_PORT:-8545}"
BLOCK_TIME="${BLOCK_TIME:-0}"
ANVIL_IMAGE="${ANVIL_IMAGE:-ghcr.io/foundry-rs/foundry:v1.5.1}"
FORK_LOG="${FORK_LOG:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fork.log}"

# The network's halt block. Only override it (FORK_BLOCK) for tests. Whatever the value, it's
# re-verified against the RPC below on every run — the script refuses to start if it doesn't
# match, rather than silently forking the wrong state.
halt_block=33391890
fork_block="${FORK_BLOCK:-${halt_block}}"
if ! [[ "${BLOCK_TIME}" =~ ^[0-9]{1,6}$ ]]; then
    echo "Error: BLOCK_TIME must be a whole number of seconds (0 = auto-mine), got: ${BLOCK_TIME}" >&2
    exit 1
fi
if ! [[ "${fork_block}" =~ ^[0-9]{1,16}$ ]]; then
    echo "Error: FORK_BLOCK must be a decimal block number, got: ${fork_block}" >&2
    exit 1
fi

missing=""
for bin in docker curl jq; do
    command -v "$bin" >/dev/null 2>&1 || missing="${missing} ${bin}"
done
if [ -n "${missing}" ]; then
    echo "Error: missing required tool(s):${missing}" >&2
    case "${missing}" in *docker*) echo "  docker: install Docker from https://docs.docker.com/get-docker/" >&2 ;; esac
    case "${missing}" in *curl*) echo "  curl:   install it with your package manager (apt, brew, ...)" >&2 ;; esac
    case "${missing}" in *jq*) echo "  jq:     install it with your package manager (apt, brew, ...)" >&2 ;; esac
    exit 1
fi
if ! docker info >/dev/null 2>&1; then
    echo "Error: docker is installed but its daemon is not reachable." >&2
    echo "Start Docker (e.g. open Docker Desktop) and check that your user may run 'docker'." >&2
    exit 1
fi
load_args=()
if [ -n "${LOAD_STATE:-}" ]; then
    if [ ! -f "${LOAD_STATE}" ]; then
        echo "Error: LOAD_STATE ${LOAD_STATE} not found." >&2
        exit 1
    fi
    LOAD_STATE="$(cd "$(dirname "${LOAD_STATE}")" && pwd)/$(basename "${LOAD_STATE}")"
    load_args=(--load-state /anvil-state/state.json)
fi
if ! command -v cast >/dev/null 2>&1; then
    echo "Warning: 'cast' not found. It is not needed to start the fork, but the next steps are (install the Foundry toolchain from https://getfoundry.sh)." >&2
fi

# Anvil runs inside a container, where 127.0.0.1/localhost is the container itself: an RPC
# served on this machine (e.g. a test node) is reached through host.docker.internal instead.
fork_url="$(printf '%s' "${L2_RPC_URL}" | sed -e 's#^\([a-zA-Z]*://\)localhost\([:/]\)#\1host.docker.internal\2#' -e 's#^\([a-zA-Z]*://\)127\.0\.0\.1\([:/]\)#\1host.docker.internal\2#')"

# From here on everything printed (this script and Anvil) goes to the screen and to
# FORK_LOG. `tee -i` ignores Ctrl-C so the log is complete; it ends by itself when Anvil closes
# the pipe.
exec > >(tee -i "${FORK_LOG}") 2>&1
echo "Saving the full output to ${FORK_LOG}"
if [ "${fork_block}" -ne "${halt_block}" ]; then
    echo "WARNING: FORK_BLOCK=${fork_block} overrides the halt block (${halt_block}). Testing only: a submission built on this fork will not be accepted."
fi

echo "Fetching latest block from ${L2_RPC_URL} ..."
hex_block="$(curl -sS -m 30 -X POST "${L2_RPC_URL}" \
    -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' | jq -r '.result')"

if [ -z "${hex_block}" ] || [ "${hex_block}" = "null" ]; then
    echo "Error: could not fetch eth_blockNumber from ${L2_RPC_URL}" >&2
    exit 1
fi
if ! [[ "${hex_block}" =~ ^0x[0-9a-fA-F]{1,16}$ ]]; then
    echo "Error: eth_blockNumber from ${L2_RPC_URL} is not a hex quantity: ${hex_block}" >&2
    exit 1
fi

latest_block="$((16#${hex_block#0x}))"
echo "Latest published block on the network: ${latest_block} (${hex_block})"

if [ "${fork_block}" -ne "${latest_block}" ]; then
    echo "Error: fork_block (${fork_block}) does not match the network's latest block (${latest_block})." >&2
    echo "This usually means the RPC endpoint is stale or wrong — do not proceed without understanding why." >&2
    exit 1
fi

echo "fork_block matches the network's latest block: ${fork_block}"
echo "Starting Anvil shadow-fork (${ANVIL_IMAGE}) on http://127.0.0.1:${ANVIL_PORT} ..."
mount_args=()
if [ -n "${LOAD_STATE:-}" ]; then
    echo "Loading the Anvil state ${LOAD_STATE} on top of the fork"
    mount_args=(-v "${LOAD_STATE}:/anvil-state/state.json:ro")
fi

# Anvil's fork cache (see FORK_CACHE above), at the path Anvil reads it from inside the container.
hex_chain="$(curl -sS -m 30 -X POST "${L2_RPC_URL}" -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}' | jq -r '.result')"
if [[ "${hex_chain}" =~ ^0x[0-9a-fA-F]{1,16}$ ]]; then
    chain_id="$((16#${hex_chain#0x}))"
    cache_in="/home/foundry/.foundry/cache/rpc/${chain_id}/${fork_block}"
    cache_file="${FORK_CACHE:-${HOME}/.foundry/cache/rpc/${chain_id}/${fork_block}/storage.json}"
    if [ "${FORK_CACHE_WRITE:-0}" = "1" ]; then
        # Only the folder is mounted and Anvil always writes storage.json in it: another file name
        # would be filled here but never found by the read-only branch below.
        if [ "$(basename "${cache_file}")" != "storage.json" ]; then
            echo "Error: FORK_CACHE must name a file called storage.json when warming the cache (got ${cache_file})." >&2
            exit 1
        fi
        mkdir -p "$(dirname "${cache_file}")"
        echo "Fork cache: $(dirname "${cache_file}") (read-write, at ${cache_in} in the container: Anvil writes storage.json there when it stops)"
        mount_args+=(-v "$(cd "$(dirname "${cache_file}")" && pwd):${cache_in}")
    elif [ -s "${cache_file}" ]; then
        echo "Fork cache: ${cache_file} (read-only)"
        mount_args+=(-v "$(cd "$(dirname "${cache_file}")" && pwd)/$(basename "${cache_file}"):${cache_in}/storage.json:ro")
    else
        echo "Fork cache: none (${cache_file} not found)"
    fi
else
    echo "Warning: could not read eth_chainId from ${L2_RPC_URL}: the fork runs without a cache."
fi
mining_args=(--block-time "${BLOCK_TIME}")
[ "${BLOCK_TIME}" != "0" ] || mining_args=()

# Auto-mine by default (BLOCK_TIME, see above), no block gas cap so a single block can hold
# every pending tx, auto-impersonate so any account can
# send txs without a per-tx anvil_impersonateAccount call, and generous fork-backend
# retries/timeout + no internal rate limiting since every cold storage slot is a
# round-trip to the upstream RPC.
#
# Gas is free on the fork (base fee, gas price and priority fee 0; the first mined block already
# has base fee 0, recovery-tx/run.sh mines it before move.sh): an impersonated account that holds
# no ETH can still send, so move.sh never needs anvil_setBalance (which the sandbox forbids, see
# recovery-tx/run.sh). Gas costs are not part of what the kit checks.
#
# Anvil listens on all interfaces inside the container, but the port is published on this
# machine's loopback only: the fork is unlocked (auto-impersonate), so it must not be
# reachable from the network.
exec docker run --rm --init \
    --name "zkevm-shadow-fork-${ANVIL_PORT}" \
    --add-host host.docker.internal:host-gateway \
    -p "127.0.0.1:${ANVIL_PORT}:8545" \
    ${mount_args[@]+"${mount_args[@]}"} \
    --entrypoint anvil \
    "${ANVIL_IMAGE}" \
    --host 0.0.0.0 \
    --port 8545 \
    --fork-url "${fork_url}" \
    --fork-block-number "${fork_block}" \
    ${mining_args[@]+"${mining_args[@]}"} \
    --disable-block-gas-limit \
    --block-base-fee-per-gas 0 \
    --gas-price 0 \
    --disable-min-priority-fee \
    --auto-impersonate \
    --retries 10 \
    --fork-retry-backoff 1000 \
    --timeout 120000 \
    --no-rate-limit \
    ${load_args[@]+"${load_args[@]}"}
