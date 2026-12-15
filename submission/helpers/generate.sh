#!/bin/bash
# Runs a case against the shadow-fork, checks it and generates every file Polygon needs
# (manifest.json, run.log and copies of recovery.json, move.sh, signatures.json, fork.log)
# into an output directory. submission/prepare-submission.sh calls this and then packs that
# directory with helpers/package.sh; run this one alone to just check that move.sh,
# recovery.json and signatures.json fit together (e.g. when verifying a case).
#
# Inputs in cases/<case-id>/:
#   move.sh          the simulated recovery: it ends with calls to the bridge (bridgeAsset /
#                    bridgeMessage), from the locked contract or from wherever its funds were moved
#   recovery.json    the outputs (bridge exits) to recover. If it is missing, this script
#                    generates it from the BridgeEvents of move.sh (recovery-tx/build-recovery.sh)
#                    and writes it to the case; if it is there, it must be exactly what move.sh gives
#   signatures.json  one signature per EOA that move.sh impersonates (made with
#                    ownership-proof/sign-message.sh, one shared nonce, AFTER recovery.json and
#                    move.sh were final: the signed message carries their hash)
#
# What it does, in order (it stops at the first problem, with what to do next):
#   1. validates cases/<case-id>/recovery.json if there is one (recovery-tx/validate-recovery.sh);
#   2. starts a fresh shadow-fork (setup/fork.sh, stopped again on exit) and checks it:
#      the fork log confirms the halt block and the RPC is up;
#   3. runs the case's move.sh against the fork (recovery-tx/run.sh) and collects every
#      transaction it mined;
#   4. builds the outputs from the BridgeEvents of those transactions
#      (recovery-tx/build-recovery.sh), checks that the bridge really took what they say (per
#      token: the bridge's ETH / token balance grew, or the wrapped token's supply shrank, by
#      exactly the amount bridged), then writes recovery.json if the case had none, or requires
#      the case's recovery.json to be identical;
#   5. works out which EOAs were impersonated (the senders) and requires a valid signature
#      in signatures.json for each of them. It never signs: if some are missing it prints
#      the commands to sign them and fails;
#   6. writes the files and manifest.json (with the sha256 of each file) to the output dir.
#
# Requires: cast, jq, curl, bc (and sha256sum or shasum), and docker for the fork.
#
# Usage (from the repo root):
#   submission/helpers/generate.sh cases/<case-id> [--out-dir <dir>] [--allow-test-fork]
#
# It starts a fresh fork itself (so it is never a fork already used by an earlier run) and
# stops it when it finishes, also on failure. It passes its own environment to
# setup/fork.sh (L2_RPC_URL, BLOCK_TIME, ANVIL_IMAGE, FORK_BLOCK...: `source setup/.env`
# first if you use one) and serves it on the port of RPC_URL.
#
# Options:
#   --out-dir <dir>     where to write the files (default: cases/<case-id>/generated). Files
#                       are overwritten; nothing else in the directory is touched.
#   --allow-test-fork   TESTING ONLY: accept a non-standard fork (another L2_RPC_URL than the
#                       official https://zkevm-rpc.com/, or FORK_BLOCK). The manifest records
#                       it (test_fork); the result is not valid for a real submission.
#
# Env overrides:
#   RPC_URL    where the fork is served (default: http://127.0.0.1:8545; it must be
#              http://127.0.0.1:<port> or http://localhost:<port>, and nothing may answer there)
#   FORK_LOG   where the fork's log is written (default: setup/fork.log)
#   NONCE      the nonce suggested in the signing commands when signatures.json is still
#              empty (default: generated). Once it has entries, their nonce is used.
#   BRIDGE_ADDRESS  TESTING ONLY (needs --allow-test-fork): another bridge contract than the
#              zkEVM bridge (see recovery-tx/build-recovery.sh)
#   Polygon side (submission/verify.sh sets them; submitters do not):
#   LOAD_STATE          an Anvil state dump the fork starts from (setup/fork.sh)
#   STATE_OUT           once every check passed, write the fork's state (Anvil dump, JSON) here
#   DEPOSIT_COUNTS_OUT  write the deposit count of each output here (recovery-tx/build-recovery.sh)
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/../.." && pwd)"
RPC_URL="${RPC_URL:-http://127.0.0.1:8545}"
FORK_LOG="${FORK_LOG:-${repo_root}/setup/fork.log}"
chain_id_expected=1101

usage() {
    echo "Usage: $0 cases/<case-id> [--out-dir <dir>] [--allow-test-fork]" >&2
}

die() {
    echo "Error: $*" >&2
    exit 1
}

step() {
    echo
    echo "==> $*"
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

case_arg=""
out_dir=""
allow_test_fork=0
while [ "$#" -gt 0 ]; do
    case "$1" in
    --out-dir)
        [ "$#" -ge 2 ] || die "--out-dir requires a directory."
        out_dir="$2"
        shift 2
        ;;
    --allow-test-fork)
        allow_test_fork=1
        shift
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    -*)
        usage
        die "unknown option '$1'."
        ;;
    *)
        [ -z "${case_arg}" ] || {
            usage
            die "only one case directory is accepted."
        }
        case_arg="$1"
        shift
        ;;
    esac
done
if [ -z "${case_arg}" ]; then
    usage
    exit 1
fi

missing_tools=""
[ -z "${STATE_OUT:-}" ] || missing_tools_extra="xxd gzip"
for bin in cast jq curl bc ${missing_tools_extra:-}; do
    command -v "${bin}" >/dev/null 2>&1 || missing_tools="${missing_tools} ${bin}"
done
if command -v sha256sum >/dev/null 2>&1; then
    sha256_cmd="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    sha256_cmd="shasum -a 256"
else
    missing_tools="${missing_tools} sha256sum"
fi
if [ -n "${missing_tools}" ]; then
    echo "Error: missing required tool(s):${missing_tools}" >&2
    case "${missing_tools}" in *cast*) echo "  cast: install the Foundry toolchain from https://getfoundry.sh" >&2 ;; esac
    exit 1
fi

sha256_of() { ${sha256_cmd} "$1" | awk '{print $1}'; }

# Amounts are 256-bit integers, beyond Bash arithmetic, so they go through bc. Values read
# from the RPC are checked to be plain digits first: they are untrusted input.
require_uint() {
    [[ "$1" =~ ^[0-9]+$ ]] || die "unexpected value from the RPC (expected an integer): $1"
}
bc_calc() { printf '%s\n' "$1" | bc; }

# --- 1. The case -------------------------------------------------------------------------

case_dir="${case_arg%/}"
[ -d "${case_dir}" ] || die "case directory '${case_dir}' not found — create it with cases/new-case.sh <case-id>."
case_dir="$(cd "${case_dir}" && pwd)"
case_id="$(basename "${case_dir}")"
recovery_path="${case_dir}/recovery.json"
move_path="${case_dir}/move.sh"
signatures_path="${case_dir}/signatures.json"
[ -f "${move_path}" ] || die "${move_path} not found."
[ -f "${signatures_path}" ] || die "${signatures_path} not found — sign first (see cases/_template/README.md step 2)."
[ -n "${out_dir}" ] || out_dir="${case_dir}/generated"
mkdir -p "${out_dir}"
out_dir="$(cd "${out_dir}" && pwd)"

step "1. Checking ${case_id}/recovery.json"
if [ -f "${recovery_path}" ]; then
    "${repo_root}/recovery-tx/validate-recovery.sh" "${recovery_path}"
else
    echo "No recovery.json yet: it is generated below from the BridgeEvents of move.sh."
fi

# --- 2. The fork -------------------------------------------------------------------------

step "2. Checking the fork"
# A non-standard fork configuration (another L2_RPC_URL, or FORK_BLOCK) is a test: it needs
# --allow-test-fork and the package is then marked as a test fork, not valid for a submission.
# The state of the fork is whatever the RPC serves, so a real one must come from the official RPC.
official_rpc="https://zkevm-rpc.com"
nonstandard=""
[ -z "${FORK_BLOCK:-}" ] || nonstandard="FORK_BLOCK is set"
if [ -n "${L2_RPC_URL:-}" ] && [ "${L2_RPC_URL%/}" != "${official_rpc}" ]; then
    nonstandard="L2_RPC_URL is not the official ${official_rpc}/"
fi
if [ -n "${BRIDGE_ADDRESS:-}" ] && [ "$(lower "${BRIDGE_ADDRESS}")" != "0x2a3dd3eb832af982ec71669e178424b10dca2ede" ]; then
    nonstandard="BRIDGE_ADDRESS is not the zkEVM bridge"
fi
if [ -n "${nonstandard}" ] && [ "${allow_test_fork}" -ne 1 ]; then
    die "non-standard fork configuration (${nonstandard}). A real submission must fork from the official RPC ${official_rpc}/ at the halt block: unset L2_RPC_URL, FORK_BLOCK and BRIDGE_ADDRESS. For a test run use --allow-test-fork (the package is then NOT valid for a real submission)."
fi
fork_pid=""
fork_container=""
stop_fork() {
    local rc=$?
    set +e
    [ -z "${fork_pid}" ] || kill "${fork_pid}" 2>/dev/null
    [ -z "${fork_container}" ] || docker rm -f "${fork_container}" >/dev/null 2>&1
    [ -z "${fork_pid}" ] || wait "${fork_pid}" 2>/dev/null
    return "${rc}"
}
rpc_answers() {
    curl -sS -m 2 -X POST "${RPC_URL}" -H 'Content-Type: application/json' \
        --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null | jq -e '.result' >/dev/null 2>&1
}
# A Bash regex (BSD sed on stock macOS does not support \| in basic regular expressions).
fork_port=""
rpc_re='^http://(127\.0\.0\.1|localhost):([0-9]{1,5})/?$'
if [[ "${RPC_URL}" =~ ${rpc_re} ]]; then
    fork_port="${BASH_REMATCH[2]}"
fi
[ -n "${fork_port}" ] || die "RPC_URL must be http://127.0.0.1:<port> (it is ${RPC_URL}): the fork is started on this machine."
if rpc_answers; then
    die "something already answers at ${RPC_URL} (a fork you started by hand?). Stop it so this script can start a fresh one: docker rm -f zkevm-shadow-fork-${fork_port}"
fi
echo "Starting the shadow-fork (setup/fork.sh) on port ${fork_port}; it is stopped when this script ends ..."
fork_container="zkevm-shadow-fork-${fork_port}"
trap stop_fork EXIT
trap 'exit 130' INT TERM
now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time * 1000' 2>/dev/null || echo $(($(date +%s) * 1000)); }
fork_t0="$(now_ms)"
ANVIL_PORT="${fork_port}" FORK_LOG="${FORK_LOG}" "${repo_root}/setup/fork.sh" >/dev/null 2>&1 &
fork_pid=$!
fork_wait=0
cache_shown=""
until rpc_answers; do
    # setup/fork.sh logs which fork cache it mounted. A state to load (LOAD_STATE) without a warm
    # cache is fetched account by account from the RPC: say so before the long wait.
    if [ -z "${cache_shown}" ] && grep -qE '^(Fork cache: |Warning: could not read eth_chainId)' "${FORK_LOG}" 2>/dev/null; then
        cache_shown=1
        grep -E '^(Fork cache: |Warning: could not read eth_chainId)' "${FORK_LOG}" | tail -n 1
        if [ -n "${LOAD_STATE:-}" ] && grep -qE '^(Fork cache: none|Warning: could not read eth_chainId)' "${FORK_LOG}"; then
            echo "WARNING: no fork cache, so Anvil fetches every account of ${LOAD_STATE##*/} from the RPC (3 requests"
            echo "         each, ~12 accounts/s on the zkEVM RPC): a state with hundreds of thousands of accounts"
            echo "         takes hours, and this script gives up after 300 s. Fill the cache once with"
            echo "         setup/warm-cache.sh <anvil-state.json> (the decompressed metafiles/anvil-state.json"
            echo "         of the latest archived run; every later state with the same accounts reuses"
            echo "         it), then run this again."
        fi
    fi
    fork_wait=$((fork_wait + 1))
    if ! kill -0 "${fork_pid}" 2>/dev/null || [ "${fork_wait}" -ge 300 ]; then
        tail -n 20 "${FORK_LOG}" >&2 2>/dev/null || true
        die "the shadow-fork did not come up (log: ${FORK_LOG})."
    fi
    sleep 1
done
fork_ms=$(($(now_ms) - fork_t0))
echo "Fork is up at ${RPC_URL} after $((fork_ms / 1000)).$(printf '%03d' $((fork_ms % 1000)))s${LOAD_STATE:+ (loading the state ${LOAD_STATE##*/})}."
[ -f "${FORK_LOG}" ] || die "${FORK_LOG} not found — the fork did not write its log."

halt_block="$(sed -n 's/^halt_block=\([0-9]*\)$/\1/p' "${repo_root}/setup/fork.sh")"
require_uint "${halt_block}"
confirmed_line="$(grep -E "^fork_block matches the network's latest block: [0-9]+$" "${FORK_LOG}" | tail -n 1 || true)"
[ -n "${confirmed_line}" ] || die "${FORK_LOG} has no \"fork_block matches the network's latest block\" line — was the fork started by setup/fork.sh, and did it get that far?"
fork_block="${confirmed_line##*: }"

test_fork=false
if [ -n "${nonstandard}" ] || grep -q "^WARNING: FORK_BLOCK=" "${FORK_LOG}" || [ "${fork_block}" != "${halt_block}" ]; then
    if [ "${allow_test_fork}" -ne 1 ]; then
        die "the fork is not at the halt block (${halt_block}; log says ${fork_block}) — a package built on it would not be accepted. Unset FORK_BLOCK."
    fi
    test_fork=true
    echo "WARNING: test fork (${nonstandard:-block ${fork_block}}) accepted by --allow-test-fork; this package is NOT valid for a real submission."
fi
echo "Fork log: fork block ${fork_block} confirmed against the network's latest block."

chain_id="$(cast chain-id --rpc-url "${RPC_URL}" 2>/dev/null)" || die "could not reach ${RPC_URL} — is setup/fork.sh running?"
require_uint "${chain_id}"
if [ "${test_fork}" = false ] && [ "${chain_id}" != "${chain_id_expected}" ]; then
    die "the RPC at ${RPC_URL} has chain id ${chain_id}, expected ${chain_id_expected} (zkEVM mainnet) — is that the shadow-fork?"
fi
head_before="$(cast block-number --rpc-url "${RPC_URL}")"
require_uint "${head_before}"
[ "${head_before}" -ge "${fork_block}" ] || die "the RPC head (${head_before}) is behind the fork block (${fork_block})."


# --- 3. Run move.sh ----------------------------------------------------------------------

step "3. Running ${case_id}/move.sh on the fork"
run_log="${out_dir}/run.log"
set +e
RPC_URL="${RPC_URL}" "${repo_root}/recovery-tx/run.sh" "${move_path}" 2>&1 | tee "${run_log}"
run_status="${PIPESTATUS[0]}"
set -e
[ "${run_status}" -eq 0 ] || die "move.sh failed (see above). Run this again: it starts a fresh fork every time."

# A tx still pending when move.sh exits (e.g. sent with `cast send --async`) would be mined after
# the head read below: it would be missing from the scan (its sender and its BridgeEvents). So
# mine a block now and require that nothing is left in the pool.
cast rpc evm_mine --rpc-url "${RPC_URL}" >/dev/null || die "could not mine a block on the fork (evm_mine)."
pool_tries=0
while :; do
    pool_status="$(cast rpc txpool_status --rpc-url "${RPC_URL}" 2>/dev/null || true)"
    pool_pending="$(jq -r '.pending // empty' <<<"${pool_status}" 2>/dev/null || true)"
    pool_queued="$(jq -r '.queued // empty' <<<"${pool_status}" 2>/dev/null || true)"
    [ "${pool_pending}" = "0x0" ] && [ "${pool_queued}" = "0x0" ] && break
    pool_tries=$((pool_tries + 1))
    if [ "${pool_tries}" -ge 30 ]; then
        die "move.sh left transactions pending in the fork's pool (pending ${pool_pending:-?}, queued ${pool_queued:-?}): they would not be covered by the checks. Make move.sh wait for every transaction (do not use --async)."
    fi
    cast rpc evm_mine --rpc-url "${RPC_URL}" >/dev/null || true
    sleep 1
done
head_after="$(cast block-number --rpc-url "${RPC_URL}")"
require_uint "${head_after}"
tx_hashes=""
n="${head_before}"
while [ "${n}" -lt "${head_after}" ]; do
    n=$((n + 1))
    block_txs="$(cast rpc eth_getBlockByNumber "$(printf '0x%x' "${n}")" false --rpc-url "${RPC_URL}" | jq -r '.transactions[]?')"
    [ -z "${block_txs}" ] || tx_hashes+="${block_txs}"$'\n'
done
[ -n "${tx_hashes}" ] || die "move.sh did not send any transaction to the fork (blocks ${head_before}..${head_after})."
echo "Transactions mined by move.sh:"
printf '%s' "${tx_hashes}" | sed 's/^/  /'

# --- 4. Senders, and the outputs (recovery.json) ------------------------------------------

step "4. Building the outputs from the BridgeEvents of move.sh"
senders=""
while IFS= read -r tx; do
    [ -z "${tx}" ] && continue
    receipt="$(cast receipt "${tx}" --json --rpc-url "${RPC_URL}")"
    status="$(jq -r '.status' <<<"${receipt}")"
    case "${status}" in 1 | 0x1) ;; *) die "transaction ${tx} reverted on the fork." ;; esac
    from="$(jq -r '.from' <<<"${receipt}")"
    [[ "${from}" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "could not read the sender of ${tx}."
    senders+="$(lower "${from}")"$'\n'
done <<<"${tx_hashes}"
senders="$(printf '%s' "${senders}" | sort -u)"

eoa_funding_file="$(mktemp)"
# tx_hashes is a newline-separated list of plain hashes (read from the RPC and used as-is).
# shellcheck disable=SC2086
built="$(RPC_URL="${RPC_URL}" EOA_FUNDING_OUT="${eoa_funding_file}" "${repo_root}/recovery-tx/build-recovery.sh" ${tx_hashes})" \
    || { rm -f "${eoa_funding_file}"; die "could not build the outputs from the transactions of move.sh — see above."; }
# EOAs that fed their own ETH / wrapped tokens into move.sh (see build-recovery.sh): manual review.
eoa_funding="$(jq -c . "${eoa_funding_file}")"
rm -f "${eoa_funding_file}"

# The bridge must have really taken what the events say. Per token (ETH also counts what the
# bridgeMessages carry): ETH stays in the bridge (its balance grows by the amount), wrapped tokens
# are burned (their total supply shrinks by the amount); build-recovery.sh refuses tokens native to
# this chain. Measured at
# the head before move.sh and now. Redundant with the events of the real bridge, kept as a check.
bridge="${BRIDGE_ADDRESS:-0x2a3DD3EB832aF982ec71669E178424b10Dca2EDe}"
eth_origin="0/0x0000000000000000000000000000000000000000"
# read_uint <cast call/balance output>: the integer, checked.
read_uint() {
    local v="${1%% *}"
    require_uint "${v}"
    printf '%s' "${v}"
}
balances="[]"
balance_failed=0
while IFS=$'\t' read -r origin total; do
    origin_network="${origin%%/*}"
    origin_address="${origin#*/}"
    if [ "${origin}" = "${eth_origin}" ]; then
        measured="bridge_balance"
        holder="${bridge}"
        before="$(read_uint "$(cast balance "${bridge}" --block "${head_before}" --rpc-url "${RPC_URL}")")"
        after="$(read_uint "$(cast balance "${bridge}" --rpc-url "${RPC_URL}")")"
    else
        measured="total_supply"
        holder="$(cast call "${bridge}" "getTokenWrappedAddress(uint32,address)(address)" "${origin_network}" "${origin_address}" --rpc-url "${RPC_URL}")"
        [[ "${holder}" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "could not read the wrapped token of (${origin_network}, ${origin_address}) from the bridge."
        before="$(read_uint "$(cast call "${holder}" "totalSupply()(uint256)" --block "${head_before}" --rpc-url "${RPC_URL}")")"
        after="$(read_uint "$(cast call "${holder}" "totalSupply()(uint256)" --rpc-url "${RPC_URL}")")"
    fi
    if [ "${measured}" = "bridge_balance" ]; then
        moved="$(bc_calc "${after} - ${before}")"
        what="the bridge's balance grew by"
    else
        moved="$(bc_calc "${before} - ${after}")"
        what="the wrapped token's supply (${holder}) shrank by"
    fi
    if [ "${moved}" = "${total}" ]; then
        echo "OK   token (${origin_network}, ${origin_address}): ${total} bridged, ${what} ${moved}"
    else
        echo "FAIL token (${origin_network}, ${origin_address}): the events say ${total} was bridged, but ${what} ${moved}." >&2
        balance_failed=1
    fi
    balances="$(jq -c --argjson on "${origin_network}" --arg oa "${origin_address}" --arg measured "${measured}" \
        --arg holder "$(lower "${holder}")" --arg before "${before}" --arg after "${after}" --arg bridged "${total}" \
        '. + [{token_info: {origin_network: $on, origin_token_address: $oa}, measured: $measured, address: $holder,
               before: $before, after: $after, bridged: $bridged}]' <<<"${balances}")"
done < <(jq -r --arg eth "${eth_origin}" '
    [.outputs[] | {key: (if .leaf_type == "Transfer" then "\(.token_info.origin_network)/\(.token_info.origin_token_address | ascii_downcase)" else $eth end), amount}]
    | group_by(.key)[] | [.[0].key, (map(.amount) | join("+"))] | @tsv' <<<"${built}" \
    | while IFS=$'\t' read -r key sum; do printf '%s\t%s\n' "${key}" "$(bc_calc "${sum}")"; done)
[ "${balance_failed}" -eq 0 ] || die "the balances do not match the BridgeEvents of move.sh (see above)."

if [ -f "${recovery_path}" ]; then
    if [ "$(jq -S . "${recovery_path}")" != "$(jq -S . <<<"${built}")" ]; then
        echo "recovery.json in the case:" >&2
        jq -c '.outputs[], {origin_SC_funds}' "${recovery_path}" | sed 's/^/  /' >&2
        echo "what move.sh gives on this fork:" >&2
        jq -c '.outputs[], {origin_SC_funds}' <<<"${built}" | sed 's/^/  /' >&2
        die "${case_id}/recovery.json does not match what move.sh does. If you changed move.sh, delete recovery.json and run this again to regenerate it — then sign again (the signatures cover both files)."
    fi
    echo "OK   recovery.json matches the BridgeEvents of move.sh ($(jq '.outputs | length' "${recovery_path}") output(s))"
else
    printf '%s\n' "${built}" >"${recovery_path}"
    "${repo_root}/recovery-tx/validate-recovery.sh" "${recovery_path}" >/dev/null
    echo "Wrote ${recovery_path} ($(jq '.outputs | length' "${recovery_path}") output(s)). Check it: it is what you recover, and what you sign."
fi

# --- 5. Proof of ownership ---------------------------------------------------------------

step "5. Proof of ownership"
eoa_senders=""
contract_senders=""
while IFS= read -r addr; do
    [ -z "${addr}" ] && continue
    # EOA or contract is decided on the state BEFORE move.sh ran: a move.sh that sets code on an
    # address (anvil_setCode) must not be able to turn an EOA into a "contract" that needs no signature.
    if [ "$(cast code "${addr}" --block "${head_before}" --rpc-url "${RPC_URL}")" = "0x" ]; then
        eoa_senders+="${addr}"$'\n'
    else
        contract_senders+="${addr}"$'\n'
    fi
done <<<"${senders}"

required="$(printf '%s' "${eoa_senders}" | sed '/^$/d' | sort -u)"
echo "EOAs that must sign (every impersonated EOA sender):"
[ -z "${required}" ] || printf '%s\n' "${required}" | sed 's/^/  /'
if [ "${eoa_funding}" != "[]" ]; then
    echo "EOAs that fed their own ETH or wrapped tokens into move.sh (those balances already exit to them"
    echo "through the first certificate, so the case needs a manual review: explain it in the email):"
    jq -r '.[] | "  \(.address): \(.amount) of token (\(.token_info.origin_network), \(.token_info.origin_token_address))"' <<<"${eoa_funding}"
fi
if [ -n "${contract_senders}" ]; then
    echo "Contracts that sent transactions (they cannot sign; their controlling EOAs must, and you"
    echo "explain that control path in the email — see submission/SUBMIT.md):"
    printf '%s' "${contract_senders}" | sed 's/^/  /'
fi

nonce=""
first_message="$(jq -r '.[0].message // empty' "${signatures_path}")"
if [ -n "${first_message}" ]; then
    nonce="${first_message#*nonce: }"
    nonce="${nonce%% — date:*}"
fi
# The manifest records the nonce of the signatures (none when nobody signs: every sender is a
# contract); a generated one is only a suggestion for the signing commands below.
signed_nonce="${nonce}"
if [ -z "${nonce}" ]; then
    nonce="${NONCE:-$(date -u +%Y%m%d%H%M%S)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')}"
fi
echo "Nonce for this case: ${nonce}"

# missing_signers: required addresses with no entry in signatures.json
signed="$(jq -r '.[]?.address // empty' "${signatures_path}" | tr '[:upper:]' '[:lower:]')"
missing=""
while IFS= read -r addr; do
    [ -z "${addr}" ] && continue
    grep -Fxq "${addr}" <<<"${signed}" || missing+="${addr}"$'\n'
done <<<"${required}"

if [ -n "${missing}" ]; then
    echo >&2
    echo "Error: these addresses have no signature in ${signatures_path}:" >&2
    printf '%s' "${missing}" | sed 's/^/  /' >&2
    echo "Sign each one (same nonce), then run this again (on a fresh fork):" >&2
    while IFS= read -r addr; do
        [ -z "${addr}" ] && continue
        echo "  ADDRESS=${addr} NONCE=${nonce} ./ownership-proof/sign-message.sh ${signatures_path} --ledger   # or --trezor | --account <name> | --keystore <path> | --interactive" >&2
    done <<<"${missing}"
    exit 1
fi

# Every entry must verify, also extra ones. (No entry at all is fine only when no EOA must sign:
# then every sender is a contract.)
if [ "$(jq 'length' "${signatures_path}")" != "0" ] || [ -n "${required}" ]; then
    "${repo_root}/ownership-proof/verify-signature.sh" "${signatures_path}" || die "signatures.json has invalid entries — see above. If recovery.json or move.sh changed after signing, every signature must be made again (they are bound to those exact files)."
fi

# --- State after move.sh (Polygon side) ---------------------------------------------------------

if [ -n "${STATE_OUT:-}" ]; then
    # anvil_dumpState returns the state as hex bytes, gzip-compressed (plain JSON on some versions).
    dump_hex="$(cast rpc anvil_dumpState --rpc-url "${RPC_URL}" | jq -r .)" || die "could not dump the fork's state (anvil_dumpState)."
    [[ "${dump_hex}" =~ ^0x([0-9a-fA-F]{2})+$ ]] || die "unexpected anvil_dumpState result."
    if [[ "${dump_hex}" == 0x1f8b* ]]; then
        printf '%s' "${dump_hex#0x}" | xxd -r -p | gzip -dc >"${STATE_OUT}"
    else
        printf '%s' "${dump_hex#0x}" | xxd -r -p >"${STATE_OUT}"
    fi
    jq -e 'type == "object" and has("accounts")' "${STATE_OUT}" >/dev/null || die "the dumped state (${STATE_OUT}) is not an Anvil state."
    # Keep only the state: the accounts, plus the head block (without its transactions) so the
    # fork that loads it continues from the same block number. The blocks, transactions, receipts
    # and per-block historical states of this run and of every earlier one are dropped: they are
    # not needed to continue from this state, and they would grow with every case. jq holds the
    # whole dump in memory: several times its size in RAM for the zkEVM state (~700k accounts).
    # Block numbers are compared as numbers, whatever their JSON form (number or hex string), and
    # the crop must keep exactly the head block: without it the next fork would continue from the
    # fork block's number and hash.
    # shellcheck disable=SC2016
    num_def='def num: tostring | if startswith("0x") then ltrimstr("0x") | ascii_downcase | explode
        | reduce .[] as $c (0; . * 16 + (if $c >= 97 then $c - 87 else $c - 48 end)) else tonumber end;'
    jq -c "${num_def}"' (.block.number | num) as $head
        | .blocks = ([(.blocks // [])[] | select((.header.number | num) == $head) | .transactions = [] | .ommers = []] | .[-1:])
        | .transactions = []
        | .historical_states = null' "${STATE_OUT}" >"${STATE_OUT}.tmp" || die "could not crop the dumped state (${STATE_OUT})."
    jq -e "${num_def}"' (.blocks | length) == 1 and (.blocks[0].header.number | num) == (.block.number | num)' \
        "${STATE_OUT}.tmp" >/dev/null || die "the cropped state (${STATE_OUT}.tmp) has no head block: compare .block.number with .blocks[].header.number in the dump."
    mv "${STATE_OUT}.tmp" "${STATE_OUT}"
    echo "Wrote the fork's state after move.sh to ${STATE_OUT} (accounts and head block only)"
fi

# --- 6. Write the files --------------------------------------------------------------------------

step "6. Writing the files to ${out_dir}"
stage="${out_dir}"
# run.log is already in place; the rest is copied unless it is already that very file.
copy_to_stage() { [ "$1" -ef "${stage}/$2" ] || cp "$1" "${stage}/$2"; }
copy_to_stage "${recovery_path}" recovery.json
copy_to_stage "${move_path}" move.sh
copy_to_stage "${signatures_path}" signatures.json
copy_to_stage "${FORK_LOG}" fork.log
[ ! -f "${case_dir}/etherscan-links.txt" ] || copy_to_stage "${case_dir}/etherscan-links.txt" etherscan-links.txt

files_json="{}"
for name in recovery.json move.sh signatures.json fork.log run.log etherscan-links.txt; do
    [ -f "${stage}/${name}" ] || continue
    files_json="$(jq -c --arg name "${name}" --arg sum "$(sha256_of "${stage}/${name}")" '. + {($name): $sum}' <<<"${files_json}")"
done

to_json_array() { printf '%s' "$1" | sed '/^$/d' | jq -R . | jq -s -c .; }
kit_commit="$(git -C "${repo_root}" rev-parse HEAD 2>/dev/null || echo unknown)"
kit_dirty=false
[ -z "$(git -C "${repo_root}" status --porcelain 2>/dev/null || true)" ] || kit_dirty=true

jq -n \
    --arg case_id "${case_id}" \
    --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg kit_commit "${kit_commit}" \
    --argjson kit_dirty "${kit_dirty}" \
    --argjson test_fork "${test_fork}" \
    --arg fork_block "${fork_block}" \
    --arg chain_id "${chain_id}" \
    --arg head_before "${head_before}" \
    --arg head_after "${head_after}" \
    --arg nonce "${signed_nonce}" \
    --argjson tx_hashes "$(to_json_array "${tx_hashes}")" \
    --argjson eoa_senders "$(to_json_array "${eoa_senders}")" \
    --argjson contract_senders "$(to_json_array "${contract_senders}")" \
    --argjson required_signers "$(to_json_array "${required}")" \
    --argjson eoa_funding "${eoa_funding}" \
    --slurpfile recovery "${recovery_path}" \
    --argjson balances "${balances}" \
    --argjson files "${files_json}" \
    '{case_id: $case_id, created_at: $created_at, kit_commit: $kit_commit, kit_dirty: $kit_dirty,
      test_fork: $test_fork, fork_block: $fork_block, chain_id: $chain_id,
      head_before: $head_before, head_after: $head_after,
      nonce: $nonce, outputs: $recovery[0].outputs, balances: $balances,
      tx_hashes: $tx_hashes, eoa_senders: $eoa_senders, contract_senders: $contract_senders,
      required_signers: $required_signers, eoa_funding: $eoa_funding, files: $files}' >"${stage}/manifest.json"

echo "Generated in ${out_dir}:"
for generated_file in "${out_dir}"/*; do echo "  ${generated_file##*/}"; done
echo
if [ "${test_fork}" = true ]; then
    echo "This was built on a TEST fork and is not valid for a real submission."
else
    echo "OK: move.sh, recovery.json and signatures.json are consistent. Pack them with submission/prepare-submission.sh."
fi
