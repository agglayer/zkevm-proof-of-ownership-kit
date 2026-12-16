#!/bin/bash
# Polygon side: verifies a submission .tgz and applies it on top of the state left by the
# recoveries already processed, giving what goes into the certificate.
#
# What it does:
#   1. runs submission/verify-submission.sh on (a private copy of) the .tgz: the package, its
#      files, signatures and manifest, on a fresh fork. Exit 3 there (manual review required)
#      carries on and is returned at the end;
#   2. finds the state to start from: the one given with --state, or else the latest one: in the
#      archive of aggkit's exit_certificate tool (STATE_URI), the
#      run folder with the highest height under <STATE_URI>/<STATE_NETWORK_ID>/ (<height>
#      zero-padded to 10 digits: the certificate's height; files stored zstd-compressed as
#      <path>.zst and listed in archive-manifest.json), and downloads its Anvil state dump
#      (STATE_FILE, which the exit tool archives among its meta files), checked against the
#      manifest (size and sha256). The first submission of all has no previous state: then the
#      network folder must be empty and --no-previous-state given (the plain fork is used);
#   3. runs the case again (submission/helpers/generate.sh) on a fork that loads that state:
#      move.sh must still give exactly the packaged recovery.json, with valid signatures, and the
#      same senders, signers and EOA funding as the package (a move.sh that behaves differently on
#      the latest state, e.g. impersonating a contract there only, is refused);
#   4. writes to the output directory:
#        recovery-verify.json  the packaged recovery.json with, in each output, the deposit_count
#                              its BridgeEvent got on that state, plus a top-level "metadata"
#                              ({"case_hash": the case hash the signatures cover,
#                              ownership-proof/case-hash.sh});
#        anvil-state-<id>.json the state after move.sh (Anvil dump, JSON): the state the next
#                              case starts from, once archived. <id> is the first 8 bytes of the
#                              case hash (16 hex chars).
#   Nothing is uploaded: both files are inputs of the exit tool's delta certificate, and its
#   --step upload archives them with that certificate's run (options.archiveMetaFiles), which is
#   where the next case starts from. A run without archive-manifest.json (an upload still going
#   on, or one that died) stops verify.sh, unless --skip-incomplete-runs says to step over it.
#   Exit code 0 = verified, 1 = not, 3 = verified but MANUAL REVIEW IS REQUIRED (see
#   verify-submission.sh).
#
# Requires: docker (with its daemon running), cast (Foundry), jq, curl, bc, tar, zstd, xxd, gzip,
# perl, and gcloud (authenticated, with read access to the bucket) for a gs:// STATE_URI.
#
# Usage (from the repo root):
#   submission/verify.sh <submission.tgz> [--out-dir <dir>] [--state <uri>] [--no-previous-state]
#                        [--skip-incomplete-runs] [--allow-test-fork]
#
# Options:
#   --out-dir <dir>       where to write recovery-verify.json and anvil-state-<id>.json (default:
#                         verify-out/<case-id>). Existing files there are overwritten.
#   --state <uri>         the Anvil state to start from, instead of the latest run's: the URI of
#                         its object in a run, gs://<bucket>/<prefix>/.../<10-digit height>/<object>
#                         (e.g. .../kit-runs/1/0000001261/metafiles/anvil-state.json.zst), or a local
#                         path with the same layout. It must be listed in that run's
#                         archive-manifest.json (as object or path), which checks its size and sha256.
#                         Not with --no-previous-state nor --skip-incomplete-runs
#   --no-previous-state   the first submission: the archive must hold no run yet, and the case
#                         runs on the plain fork
#   --skip-incomplete-runs step over runs without archive-manifest.json (an upload that died
#                         half-way: check that no exit tool is still uploading it) and use the
#                         latest complete run
#   --allow-test-fork     TESTING ONLY: see verify-submission.sh
#
# Env overrides:
#   STATE_URI         the exit tool's archive base (its options.archiveURI): gs://<bucket>/<prefix>,
#                     or a local directory with the same layout (default
#                     gs://polygonlabs-zkevm-prod-let-archive/kit-runs)
#   STATE_NETWORK_ID  the network folder between STATE_URI and the heights (default 1, zkEVM's
#                     network ID, as aggkit's <archiveURI>/<networkID>/<height>; empty: runs are
#                     <STATE_URI>/<height>/)
#   STATE_FILE        the state dump's path in a run, as listed in archive-manifest.json (default
#                     metafiles/anvil-state.json: where the exit tool's --step upload puts the
#                     options.archiveMetaFiles entry anvil-state.json)
#   RPC_URL, FORK_LOG and the settings of setup/fork.sh, as in verify-submission.sh
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
STATE_URI="${STATE_URI:-gs://polygonlabs-zkevm-prod-let-archive/kit-runs}"
STATE_NETWORK_ID="${STATE_NETWORK_ID-1}"
STATE_FILE="${STATE_FILE:-metafiles/anvil-state.json}"

usage() {
    echo "Usage: $0 <submission.tgz> [--out-dir <dir>] [--state <uri>] [--no-previous-state] [--skip-incomplete-runs] [--allow-test-fork]" >&2
}

die() {
    echo >&2
    echo "FAIL: $*" >&2
    exit 1
}

step() {
    echo
    echo "==> $*"
}

tgz=""
out_dir=""
gen_flags=""
no_previous=0
skip_incomplete=0
state_uri=""
while [ "$#" -gt 0 ]; do
    case "$1" in
    --no-previous-state)
        no_previous=1
        shift
        ;;
    --skip-incomplete-runs)
        skip_incomplete=1
        shift
        ;;
    --state)
        [ "$#" -ge 2 ] || die "--state requires the URI of a state object."
        state_uri="$2"
        shift 2
        ;;
    --out-dir)
        [ "$#" -ge 2 ] || die "--out-dir requires a directory."
        out_dir="$2"
        shift 2
        ;;
    --allow-test-fork)
        gen_flags="${gen_flags} --allow-test-fork"
        shift
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    -*)
        usage
        echo "Error: unknown option '$1'." >&2
        exit 1
        ;;
    *)
        [ -z "${tgz}" ] || {
            usage
            echo "Error: only one .tgz is accepted." >&2
            exit 1
        }
        tgz="$1"
        shift
        ;;
    esac
done
if [ -z "${tgz}" ]; then
    usage
    exit 1
fi
[ -f "${tgz}" ] || { echo "Error: ${tgz} not found." >&2; exit 1; }

if [ -n "${state_uri}" ]; then
    [ "${no_previous}" -eq 0 ] || die "--state and --no-previous-state exclude each other."
    [ "${skip_incomplete}" -eq 0 ] || die "--state and --skip-incomplete-runs exclude each other."
    # <run>/<object>: the run is the last folder named by a 10-digit height.
    state_uri="${state_uri#file://}"
    [[ "${state_uri}" =~ ^(.+)/([0-9]{10})/([A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*)$ && "/${BASH_REMATCH[3]}/" != */../* ]] \
        || die "--state must be <run>/<object>, the run a folder named by a 10-digit height (e.g. gs://<bucket>/kit-runs/1/0000001261/metafiles/anvil-state.json.zst)."
    state_run="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    state_height="${BASH_REMATCH[2]}"
    state_rel="${BASH_REMATCH[3]}"
fi

# The archive: gs:// through gcloud, anything else a local directory (file:// accepted). With
# --state, the store is the one of that URI.
state_base="${STATE_URI%/}"
[ -z "${state_uri}" ] || state_base="${state_run}"
case "${state_base}" in
gs://*) store=gcs ;;
*)
    store=local
    state_base="${state_base#file://}"
    ;;
esac
[[ "${STATE_NETWORK_ID}" =~ ^[0-9]*$ ]] || { echo "Error: STATE_NETWORK_ID must be a number (or empty)." >&2; exit 1; }
[[ "${STATE_FILE}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ && "/${STATE_FILE}/" != */../* ]] \
    || { echo "Error: STATE_FILE must be a relative path inside a run." >&2; exit 1; }

missing_tools=""
for bin in cast jq curl bc tar zstd xxd gzip perl; do
    command -v "${bin}" >/dev/null 2>&1 || missing_tools="${missing_tools} ${bin}"
done
[ "${store}" != gcs ] || command -v gcloud >/dev/null 2>&1 || missing_tools="${missing_tools} gcloud"
if command -v sha256sum >/dev/null 2>&1; then
    sha256_cmd="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    sha256_cmd="shasum -a 256"
else
    missing_tools="${missing_tools} sha256sum"
fi
if [ -n "${missing_tools}" ]; then
    echo "Error: missing required tool(s):${missing_tools}" >&2
    exit 1
fi
sha256_of() { ${sha256_cmd} "$1" | awk '{print $1}'; }
size_of() { wc -c <"$1" | tr -d ' '; }

# store_ls <prefix>: the names directly under it, one per line (nothing when the prefix does not
# exist). store_get <object> <file>.
store_ls() {
    if [ "${store}" = gcs ]; then
        local out
        if ! out="$(gcloud storage ls "$1/" 2>&1)"; then
            case "${out}" in *"matched no objects"*) return 0 ;; esac
            printf '%s\n' "${out}" >&2
            return 1
        fi
        printf '%s\n' "${out}" | sed -e 's#/$##' -e 's#.*/##'
    else
        [ -d "$1" ] || return 0
        ls -1 "$1"
    fi
}
store_get() {
    if [ "${store}" = gcs ]; then
        gcloud storage cat "$1" >"$2"
    else
        cp "$1" "$2"
    fi
}

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT
# A private copy: the file checked in step 1 is the one used afterwards.
cp "${tgz}" "${work_dir}/submission.tgz"

# --- 1. The package ----------------------------------------------------------------------------

step "1. Verifying the package on a fresh fork (submission/verify-submission.sh)"
set +e
# gen_flags is unquoted on purpose: empty or a list of plain flags.
# shellcheck disable=SC2086
"${script_dir}/verify-submission.sh" "${work_dir}/submission.tgz" ${gen_flags}
verify_status=$?
set -e
case "${verify_status}" in
0 | 3) ;;
*) die "the package does not verify — see above." ;;
esac
# verify-submission.sh checked the package (paths, file types, hashes): unpack it again here.
# awk reads the whole listing: head would close the pipe early and tar would die of SIGPIPE (pipefail).
case_id="$(tar -tzf "${work_dir}/submission.tgz" | awk -F/ 'NR == 1 { print $1 }')"
mkdir "${work_dir}/pkg"
tar -xzf "${work_dir}/submission.tgz" -C "${work_dir}/pkg" --no-same-owner
case_dir="${work_dir}/pkg/${case_id}"
[ -n "${out_dir}" ] || out_dir="verify-out/${case_id}"
mkdir -p "${out_dir}"
out_dir="$(cd "${out_dir}" && pwd)"

# --- 2. The state to start from ---------------------------------------------------------------

manifest="${work_dir}/archive-manifest.json"
state_json=""
height=""
if [ -n "${state_uri}" ]; then
    step "2. Fetching the state given with --state (${state_uri})"
    run_base="${state_run}"
    height="${state_height}"
    store_get "${run_base}/archive-manifest.json" "${manifest}" 2>/dev/null \
        || die "${run_base} has no archive-manifest.json: not a complete run (is the --state URI right?)."
    echo "Run: height $((10#${height})) (${run_base})"
    entry_key="${state_rel}"
else
    network_base="${state_base}${STATE_NETWORK_ID:+/${STATE_NETWORK_ID}}"
    step "2. Fetching the latest state from ${network_base}"
    entries="$(store_ls "${network_base}")" || die "could not list ${network_base}."
    heights="$(printf '%s\n' "${entries}" | grep -E '^[0-9]{10}$' | sort -r || true)"
    # height: the latest complete run (with archive-manifest.json), the one the case runs on. Runs
    # without a manifest are an upload still going on or one that died: they stop us, unless
    # --skip-incomplete-runs.
    incomplete=""
    for h in ${heights}; do
        if store_get "${network_base}/${h}/archive-manifest.json" "${manifest}" 2>/dev/null; then
            height="${h}"
            break
        fi
        [ "${skip_incomplete}" -eq 1 ] \
            || die "${network_base}/${h} has no archive-manifest.json: the run is incomplete (still uploading?). If an earlier upload died there, run again with --skip-incomplete-runs."
        incomplete="${incomplete} $((10#${h}))"
    done
    [ -z "${incomplete}" ] || echo "Skipping incomplete run(s) (no archive-manifest.json):${incomplete}"
    if [ "${no_previous}" -eq 1 ]; then
        [ -z "${height}" ] || die "--no-previous-state is only for the first submission, but ${network_base} already has runs (latest: height $((10#${height})))."
        others="$(printf '%s\n' "${entries}" | grep -vE '^([0-9]{10})?$' || true)"
        [ -z "${others}" ] || die "--no-previous-state needs an empty network folder, but ${network_base} holds: $(printf '%s' "${others}" | tr '\n' ' ')(is STATE_URI / STATE_NETWORK_ID right?)"
        echo "No previous state (--no-previous-state, no run in the archive): the case runs on the plain fork."
    else
        [ -n "${height}" ] || die "no complete run folder (10-digit height) under ${network_base}. If this is the very first submission, run again with --no-previous-state."
        run_base="${network_base}/${height}"
        echo "Latest run: height $((10#${height})) (${run_base})"
    fi
    entry_key="${STATE_FILE}"
fi
if [ -n "${height}" ]; then
    # Manifest versions 1 and 2 (aggkit v0.12.0-rc8 and later: version 2 only adds the run's
    # parameters) and data version 1 (absent in the first runs: 1); a newer one needs a newer kit.
    jq -e '(.version == 1 or .version == 2) and ((.dataVersion // 1) == 1) and .compression == "zstd" and (.files | type) == "array"' "${manifest}" >/dev/null 2>&1 \
        || die "unexpected archive-manifest.json in ${run_base} (expected version 1 or 2, data version 1, zstd): a run written by a newer exit tool needs a newer kit."
    # The manifest entry, by path (STATE_FILE) or, for --state, by object name too.
    entry="$(jq -c --arg p "${entry_key}" '[.files[] | select(.path == $p or .object == $p)] | if length == 1 then .[0] else null end' "${manifest}")"
    [ "${entry}" != "null" ] || die "the run at ${run_base} has no ${entry_key} (archive-manifest.json does not list it)."
    state_path="$(jq -r '.path' <<<"${entry}")"
    object="$(jq -r '.object' <<<"${entry}")"
    want_size="$(jq -r '.size' <<<"${entry}")"
    want_sha="$(jq -r '.sha256' <<<"${entry}")"
    [[ "${object}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ && "/${object}/" != */../* ]] || die "unsafe object name in archive-manifest.json: ${object}"
    [[ "${want_size}" =~ ^[0-9]+$ && "${want_sha}" =~ ^[0-9a-f]{64}$ ]] || die "bad size or sha256 for ${state_path} in archive-manifest.json."
    store_get "${run_base}/${object}" "${work_dir}/state.json.zst" || die "could not download ${run_base}/${object}."
    zstd -q -d -c "${work_dir}/state.json.zst" >"${work_dir}/state.json" || die "${run_base}/${object} is not valid zstd."
    [ "$(size_of "${work_dir}/state.json")" = "${want_size}" ] || die "${state_path}: size differs from archive-manifest.json."
    [ "$(sha256_of "${work_dir}/state.json")" = "${want_sha}" ] || die "${state_path}: sha256 differs from archive-manifest.json."
    jq -e 'type == "object" and has("accounts")' "${work_dir}/state.json" >/dev/null 2>&1 || die "${state_path} is not an Anvil state dump."
    echo "OK   ${state_path} (sha256 ${want_sha})"
    state_json="${work_dir}/state.json"
fi

# --- 3. The case on that state -----------------------------------------------------------------

step "3. Running ${case_id} on a fork that loads that state (or the plain fork, first submission)"
# gen_flags is unquoted on purpose: empty or a list of plain flags.
# shellcheck disable=SC2086
FORK_LOG="${FORK_LOG:-${work_dir}/fork.log}" LOAD_STATE="${state_json}" \
    STATE_OUT="${work_dir}/state-after.json" DEPOSIT_COUNTS_OUT="${work_dir}/deposit-counts.json" \
    "${script_dir}/helpers/generate.sh" "${case_dir}" --out-dir "${work_dir}/generated" ${gen_flags} \
    || die "the case does not hold up on the latest state — see above."
# The same case on the latest state must behave as in the package (step 1 checked that one against
# a fresh fork): the same senders, signers and EOA funding. A move.sh that branches on the state
# could otherwise take the owner's path on the plain fork and impersonate a contract here.
same_run='{eoa_senders: ([.eoa_senders[] | ascii_downcase] | sort),
           contract_senders: ([.contract_senders[] | ascii_downcase] | sort),
           required_signers: ([.required_signers[] | ascii_downcase] | sort),
           eoa_funding: ([(.eoa_funding // [])[] | .address |= ascii_downcase] | sort_by(.address))}'
compare_failed=0
for key in eoa_senders contract_senders required_signers eoa_funding; do
    c="$(jq -c "${same_run} | .${key}" "${case_dir}/manifest.json")"
    f="$(jq -c "${same_run} | .${key}" "${work_dir}/generated/manifest.json")"
    if [ "${c}" = "${f}" ]; then
        echo "OK   ${key} as in the package"
    else
        echo "FAIL ${key}: the package says ${c}, the latest state gives ${f}" >&2
        compare_failed=1
    fi
done
[ "${compare_failed}" -eq 0 ] || die "move.sh does not behave on the latest state as in the package (see above)."

# --- 4. recovery-verify.json and the new state -------------------------------------------------

step "4. Writing ${out_dir}"
case_hash="$("${repo_root}/ownership-proof/case-hash.sh" "${case_dir}")"
[[ "${case_hash}" =~ ^[0-9a-f]{64}$ ]] || die "unexpected case hash: ${case_hash}"
jq -e --slurpfile dc "${work_dir}/deposit-counts.json" '($dc[0] | length) == (.outputs | length)' "${case_dir}/recovery.json" >/dev/null \
    || die "the deposit counts do not match the outputs of recovery.json."
jq --slurpfile dc "${work_dir}/deposit-counts.json" --arg h "${case_hash}" \
    '{version, metadata: {case_hash: $h},
      outputs: [.outputs | to_entries[] | .value + {deposit_count: $dc[0][.key]}],
      origin_SC_funds}' "${case_dir}/recovery.json" >"${out_dir}/recovery-verify.json"
state_name="anvil-state-${case_hash:0:16}.json"
cp "${work_dir}/state-after.json" "${out_dir}/${state_name}"
echo "  recovery-verify.json  (deposit counts $(jq -r '[.outputs[].deposit_count] | map(tostring) | join(", ")' "${out_dir}/recovery-verify.json"); case hash ${case_hash})"
echo "  ${state_name}  (the state after move.sh, sha256 $(sha256_of "${out_dir}/${state_name}"))"

if [ -z "${height}" ]; then
    applied="ON THE PLAIN FORK (first submission)"
elif [ -n "${state_uri}" ]; then
    applied="ON THE GIVEN STATE (height $((10#${height})))"
else
    applied="ON THE LATEST STATE (height $((10#${height})))"
fi
echo
if [ "${verify_status}" -eq 3 ]; then
    echo "APPLIED ${applied} — MANUAL REVIEW REQUIRED: ${tgz##*/} (case ${case_id}); see step 1."
    exit 3
fi
echo "VERIFIED AND APPLIED ${applied}: ${tgz##*/} (case ${case_id})"
