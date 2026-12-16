# AGENTS.md

Single source of truth for agents working in this repo. `CLAUDE.md` imports this file via
`@AGENTS.md`, so Claude Code, Codex, and any other agent that reads `AGENTS.md` share the same
instructions.

---

## Behavioral Guidelines

Behavioral guidelines to reduce common LLM coding mistakes. (Adapted from Andrej Karpathy's
[CLAUDE.md](https://github.com/multica-ai/andrej-karpathy-skills/blob/main/CLAUDE.md).)

**Tradeoff:** These guidelines bias toward caution over speed. For trivial tasks, use judgment.

### 1. Think Before Coding
**Don't assume. Don't hide confusion. Surface tradeoffs.**
- State your assumptions explicitly. If uncertain, ask.
- If multiple interpretations exist, present them — don't pick silently.
- If a simpler approach exists, say so. Push back when warranted.
- If something is unclear, stop. Name what's confusing. Ask.

### 2. Simplicity First
**Minimum code that solves the problem. Nothing speculative.**
- No features beyond what was asked.
- No abstractions for single-use code.
- No "flexibility" or "configurability" that wasn't requested.
- If you write 200 lines and it could be 50, rewrite it.

Ask yourself: "Would a senior engineer say this is overcomplicated?" If yes, simplify.

### 3. Surgical Changes
**Touch only what you must. Clean up only your own mess.**
- Don't "improve" adjacent code, comments, or formatting.
- Don't refactor things that aren't broken.
- Match existing style, even if you'd do it differently.
- Remove imports/variables YOUR changes made unused; leave pre-existing dead code unless asked.

The test: every changed line should trace directly to the request.

### 4. Goal-Driven Execution
**Define success criteria. Loop until verified.**
- "Add validation" → "Write tests for invalid inputs, then make them pass."
- "Fix the bug" → "Write a test that reproduces it, then make it pass."

For multi-step tasks, state a brief plan with a verify step for each item.

---

## Third-Party Tool Docs

The third-party dependencies are the Foundry toolchain (`anvil`, `cast`) and Docker (`fork.sh` runs
`anvil` from the `ghcr.io/foundry-rs/foundry` image). Foundry's CLI flags change
between releases, so check `cast <cmd> --help` or the **context7** MCP rather than relying on
training data. If the context7 MCP server is not available, set it up:
https://context7.com/install

---

## Project Overview

Self-service toolkit for stakeholders whose funds are locked in Smart Contracts on the halted
Polygon zkEVM mainnet. A stakeholder runs an Anvil shadow-fork of the halt state, simulates the
transactions that would recover their funds (impersonating whatever addresses
are needed) so that the locked funds go into the zkEVM bridge (`bridgeAsset` / `bridgeMessage`),
then proves ownership by signing a fixed message with every EOA involved. Each `BridgeEvent` becomes
one output (bridge exit) of the case's `recovery.json`. Polygon
verifies the submission and, separately, issues an ad-hoc recovery certificate.

The kit **only simulates and proves** — it never moves real funds, never talks to L1, and does not
generate certificates. The end users are often not developers, so user-facing docs must stay
plain and step-by-step.

## Repository Structure

- `setup/` — `fork.sh` starts the Anvil shadow-fork pinned to the halt block; `.env.example` holds
  the optional overrides (`L2_RPC_URL`, `ANVIL_PORT`, `BLOCK_TIME`, `ANVIL_IMAGE`, `FORK_LOG`, test-only `FORK_BLOCK`).
  `BLOCK_TIME=0` (default) is auto-mine: one block per tx, no empty blocks (Anvil keeps a full state
  copy per block, ~0.4 GB each with the zkEVM state loaded). `fork.sh` mounts Anvil's fork cache
  (`~/.foundry/cache/rpc/<chain id>/<fork block>/storage.json`, `FORK_CACHE`) read-only, because Anvil
  replaces it on exit with only what that run fetched; `warm-cache.sh <state>` (Polygon side) fills
  it with every account of a state dump (mounted read-write via `FORK_CACHE_WRITE=1`), without which
  loading the ~700k-account zkEVM state takes hours (`generate.sh` warns when a `LOAD_STATE` has no cache). `fork.sh`
  also saves its full output to `setup/fork.log`, unmasked: a submission must fork from the official RPC `https://zkevm-rpc.com/`, and `helpers/generate.sh` refuses another `L2_RPC_URL` or a `FORK_BLOCK` unless `--allow-test-fork` (the package is then marked `test_fork`), so the log has no API key.
- `recovery-tx/` — `impersonate-and-move.template.sh` (annotated template), `run.sh` (runs a
  case's `move.sh` against the fork, inside a sandbox container), `build-recovery.sh` (builds
  `recovery.json` from tx hashes: one output per `BridgeEvent` of the zkEVM bridge, with
  aggkit's bridgesync names for the event's fields, plus a top-level `origin_SC_funds` section
  (per output, the contract that paid, by balance diff over the call traces and Transfer logs: the
  contract that lost that asset; with several, the first one up the bridge call's call chain;
  refused if none, or if a contract is credited more than it lost; then summed per contract);
  lists EOAs whose ETH or wrapped-token balance went down in `move.sh` (`EOA_FUNDING_OUT` →
  manifest `eoa_funding` → manual review); runs `validate-recovery.sh` on its result, so what aggkit
  refuses as an exit (Transfer of 0, Message without data, placeholder destination, duplicate leaf)
  is refused before signing; refuses bridgeAsset to
  a network other than 0 and of a token native to the chain (origin network = the bridge's `networkID()`); `BRIDGE_ADDRESS` is a test-only override), `validate-recovery.sh` (offline check of a case's `recovery.json`; its schema
  lives there), `list-impersonated.sh` (derives senders from receipts and verifies a case's
  `signatures.json`), `certificate-to-move.sh` (Polygon side, not part of a
  submission: from an agglayer exit certificate of aggkit's `exit_certificate` tool, writes the
  `move.sh` that replays its bridge exits in order, one per block, so the fork ends at the state after
  the certificate; the generated script checks `getRoot()` against `prev_local_exit_root` before any
  transaction, each exit's deposit count, and the final `getRoot()` against `new_local_exit_root`. Senders: a `Transfer`'s `dest_address`, a `Message`'s
  `token_info.origin_token_address`, with their own funds; `--fund <address>` makes the impersonated
  bridge give that sender each exit's amount first (ETH transfer or wrapped-token mint — transactions,
  not cheat codes, so it runs in the sandbox); `--metadata` gives the Messages' raw metadata, checked
  against the certificate's hash. Every certificate field is pattern-checked before it is written
  into the script; a field with whitespace or a control character is refused, and the exits read must
  be the certificate's, in order).
- `ownership-proof/` — `message-template.txt` (the fixed proof message, bound to the case by the
  case hash), `case-hash.sh` (the case hash: sha256 of the sha256 lines of
  `recovery.json` and `move.sh`), `sign-message.sh` (EIP-191 signing via hardware wallet / keystore /
  hidden prompt, or `--print-message` for Etherscan Verified Signatures; fills the message with the case
  hash of the case's `recovery.json` and `move.sh`), and `verify-signature.sh` (verifies every entry of a
  `signatures.json` against its case directory; the single source of the signature rules, also called
  by `list-impersonated.sh` and `generate.sh`).
- `cases/` — `new-case.sh` copies `_template/` to `cases/<case-id>/` per stakeholder (`README.md`,
  `move.sh`, `signatures.json`). `recovery.json` is not in the template: the first run of
  `prepare-submission.sh` generates it from `move.sh` — `{version: 1, outputs: [...]}`, each output
  `leaf_type` (`"Transfer"` bridgeAsset, `"Message"` bridgeMessage), `token_info` (`origin_network`, `origin_token_address`),
  `destination_network` (0 for bridgeAsset), `destination_address`, `amount` (string), `metadata`
  (hex, not decoded); no deposit count. A top-level `origin_SC_funds` section lists the contracts
  that held the funds (`[{address, tokens: [{token_info, amount}]}]`; a Message's ETH is token
  0 / 0x0...0); the validator checks that, per token, it totals the outputs.
- `submission/` — `prepare-submission.sh` is the one script stakeholders run: it pre-checks the case
  (`move.sh` present and without template placeholders, `recovery.json` valid if present), runs
  `helpers/generate.sh`, packs its output with `helpers/package.sh` and prints where to send the
  `.tgz` and how to verify it. `helpers/generate.sh` runs a case against the fork and checks it:
  validates `recovery.json` (if present), checks `fork.log`, runs `move.sh`, derives the senders from
  the mined blocks, builds the outputs with `build-recovery.sh`, checks per token that the bridge's balance grew
  (ETH) or the wrapped token's supply shrank by exactly the bridged amount
  (amounts through `bc`: they are 256-bit), writes `recovery.json` into the case when it is missing
  or else requires it to equal the built one (`jq -S`), requires a valid signature in the (pre-filled)
  `signatures.json` for every EOA sender — it never signs, it prints the
  `sign-message.sh` commands for the missing ones — and writes the files plus `manifest.json` (sha256
  of each file) to an output dir. It starts a fresh fork with `setup/fork.sh` and stops it on exit
  (it refuses to run if something already answers on `RPC_URL`'s port). It is also what a verifier runs to check that `move.sh`,
  `recovery.json` and `signatures.json` fit together. `helpers/package.sh` only packs that output
  into `<case-id>-<timestamp>.tgz`. `verify-submission.sh <tgz>` is the Polygon-side check (also runnable
  by the stakeholder): it unpacks the `.tgz` safely (untrusted: one `<case-id>/` folder, regular files,
  no `..`), checks the manifest sha256s, re-runs the case on a fresh fork through `helpers/generate.sh`
  (recovery.json, impersonated senders, signatures) and compares outputs, balances, nonce,
  fork block and senders with `manifest.json` (not tx hashes/gas). The packaged `move.sh`
  runs in the sandbox (see the invariants). `verify.sh <tgz>` (Polygon side) runs `verify-submission.sh`,
  then takes the highest-height complete run under `<STATE_URI>/<STATE_NETWORK_ID>/` (default
  `gs://polygonlabs-zkevm-prod-let-archive/kit-runs` and `1`: the archive aggkit's `exit_certificate`
  tool writes with `--step upload`, one run per certificate height, `<10-digit height>/`, `<path>.zst`
  objects, `archive-manifest.json` with size/sha256; `STATE_URI` gs:// via gcloud or a local dir; a run
  without manifest stops it unless `--skip-incomplete-runs`), loads its Anvil dump (`STATE_FILE`,
  default `metafiles/anvil-state.json`, the tool's `options.archiveMetaFiles` entry; none with
  `--no-previous-state`, only for an empty network folder; `--state <run>/<object>` names the state
  instead of the latest run's, still checked against that run's manifest) into the fork
  (`setup/fork.sh` `LOAD_STATE`), re-runs the case with `generate.sh` (`STATE_OUT`,
  `DEPOSIT_COUNTS_OUT` → `build-recovery.sh`; its senders, signers and `eoa_funding` must equal the
  package's manifest) and writes `recovery-verify.json` (recovery.json +
  per-output `deposit_count` + top-level `metadata.case_hash`) and the new `anvil-state-<first 8 bytes
  of the case hash>.json` (`generate.sh` crops the dump to the accounts and the head block: no blocks,
  transactions or historical states). It uploads nothing: the exit tool archives both with the delta
  certificate's run (`--step upload`, `options.archiveMetaFiles`). `generate.sh` prints how long
  the fork took to come up. `SUBMIT.md` says what the stakeholder sends back to Polygon (the `.tgz`, plus the email) and what is in it.
- `test/e2e/` — end-to-end tests, run by `.github/workflows/e2e.yml`: `run.sh` (geth `--dev` in
  Docker + `setup/fork.sh` + a whole case through `prepare-submission.sh`) and
  `certificate-to-move.sh` (anvil in Docker + `MockBridge.sol` + `setup/fork.sh`: a small certificate
  through `recovery-tx/certificate-to-move.sh` and `recovery-tx/run.sh`).

Fork-state verification lives inside `setup/fork.sh` (it refuses to start unless the RPC's
latest block is the halt block); there is no separate verifier for it.

## Tech Stack

Plain Bash on top of Foundry (`cast`; `anvil` runs in Docker), plus `curl` and `jq`. No Node, Go, or package
manager. Scripts must run on macOS's stock Bash 3.2 as well as Linux Bash 5.

## End-to-End Workflow

All commands run from the **repo root**.

```bash
# 1. (Optional, only to try move.sh by hand) Fork in its own terminal, leave running.
#    prepare-submission.sh (step 5) starts its own fork, so you don't need this for the submission.
cd setup && cp .env.example .env && source .env && ./fork.sh

# 2. Start a case and fill in cases/<case-id>/move.sh (it moves the locked funds into the bridge)
cases/new-case.sh <case-id>
./recovery-tx/run.sh cases/<case-id>/move.sh
#    recovery.json from the tx hashes it printed (on that fork), or let step 5 write it:
./recovery-tx/build-recovery.sh <tx-hash> ... > cases/<case-id>/recovery.json

# 3. Sign — once per EOA sender, same NONCE for the whole case
ADDRESS=0x... NONCE=<nonce> ./ownership-proof/sign-message.sh cases/<case-id>/signatures.json --ledger
#    (or --trezor | --account <name> | --keystore <path> | --interactive)
#    No terminal? ADDRESS=0x... NONCE=<nonce> ./ownership-proof/sign-message.sh --print-message
#    and sign at https://etherscan.io/verifiedSignatures

# 4. Check every sender is covered and every signature is valid
./recovery-tx/list-impersonated.sh --signatures cases/<case-id>/signatures.json <tx-hash> ...
#    (signatures only, no fork needed: ./ownership-proof/verify-signature.sh cases/<case-id>/signatures.json)

# 5. Package. It starts (and afterwards stops) its own fresh fork — stop the one from step 1 first
#    (it refuses to run while something answers on the port). It repeats steps 2-4
#    itself (writing recovery.json if missing), fails listing the signatures missing from
#    signatures.json and writes the .tgz to
#    submit, then says where to send it; see submission/SUBMIT.md.
#    Only check (no .tgz): ./submission/helpers/generate.sh cases/<case-id>
./submission/prepare-submission.sh cases/<case-id>
```

## Invariants (do not break)

- **No raw private keys, ever.** `sign-message.sh` delegates to `cast wallet sign` with a signer
  flag and rejects `--private-key*` / `--mnemonic*`. Never add a code path, env var, or doc
  example that puts key material on a command line or in a file.
- **`move.sh` only ever runs in the sandbox.** It is a script written by the submitter and runs
  both when generating a package and when Polygon verifies one, so `recovery-tx/run.sh` runs it in a
  Docker container on a `--internal` network (only the fork's container is attached, as `anvil`), with
  a read-only rootfs, no capabilities, `no-new-privileges`, limits on memory/CPU/pids/time, and only
  `move.sh` mounted (read-only). It reaches the fork only through `recovery-tx/sandbox/rpc-proxy.py`,
  a JSON-RPC allowlist (`eth_*`, `net_*`, `web3_*`, `anvil_impersonateAccount`/`stopImpersonating`,
  `evm_mine`, `txpool_*`): the state cheat codes (`anvil_setBalance`/`setStorageAt`/`setCode`/`reset`,
  `evm_snapshot`...) are refused, otherwise a `move.sh` could fake the balances the checks compare, or
  make the fork fetch a URL. Gas is free on the fork so none is needed. Do not widen the allowlist
  without a security review. Don't add a host-execution path, mount case files or keys into it,
  or pass the environment through. Consequence: `move.sh` must be self-contained and use `${RPC_URL}`. The sandbox image is built from
  `recovery-tx/sandbox/Dockerfile` (Foundry + `jq` + `curl`); keep it minimal.
- **Contracts can't sign.** Ownership of an impersonated contract is proven by signatures from
  the EOA(s) that control it on-chain. `list-impersonated.sh` lists contract senders (non-empty
  `cast code`, decided on the state before `move.sh`) separately instead of requiring a signature for
  them, and `verify-submission.sh` then ends with "MANUAL REVIEW REQUIRED" and exit code 3 instead of a
  plain `VERIFIED` (nothing automatic proves who controls a contract). That includes impersonating the
  locked contract itself. The same goes for a non-empty `eoa_funding`: an EOA fed its own ETH or wrapped
  tokens (already exited to it by the first certificate) into `move.sh`, and nothing automatic tells
  whether the outputs credited to `origin_SC_funds` are paid with them (e.g. a swap on a pool).
- **`recovery.json` is derived, never trusted.** It is generated from the `BridgeEvent`s of a fresh
  run of `move.sh`, and a submitted one must equal what a fresh run gives. Don't add a path that
  accepts hand-written outputs or a non-default `BRIDGE_ADDRESS` without `--allow-test-fork`.
- **The proof message is fixed.** `message-template.txt` must stay identical to the copies in
  `README.md` and `cases/_template/README.md` (it carries the case hash, so signatures are bound to a
  case's `recovery.json` and `move.sh`). Changing it invalidates every signature already
  collected, so treat it as a breaking change and ask first.
- **`halt_block=33391890` is the network's halt block.** `FORK_BLOCK` can override it for tests only (it
  prints a warning, kept in `fork.log`). Either way it is re-verified against the RPC on every
  run; don't change it or relax the check.
- **RPC responses are untrusted input.** Validate them (e.g. regex-check hex quantities) before
  using them in arithmetic or commands — Bash `$(( ))` evaluates variable contents recursively.
- **A signature only counts if it verifies.** `verify-signature.sh` requires `message` to be
  exactly the template filled in with the entry's own address and the case hash of its
  `recovery.json` + `move.sh` (so a signature cannot be reused
  in another case, nor after a file changed), `cast wallet verify` to recover that address from
  `signature`, one shared nonce per file, and no duplicate addresses. Keep these rules in that one
  script — don't reimplement them elsewhere.

## Conventions

- Commit messages and PR titles follow Conventional Commits (`feat:`, `fix:`, `docs:`, …).
- Every script: `#!/bin/bash`, a header comment (purpose, required env vars, usage),
  `set -euo pipefail`, then the dependency-check loop (`for bin in cast jq; do ... command -v ...`).
- Errors go to stderr and exit non-zero with a message that tells a non-developer what to do next.
- Env vars for configuration (`RPC_URL`, `ADDRESS`, `NONCE`), positional args for paths. Defaults
  use `${VAR:-default}`; `RPC_URL` defaults to `http://127.0.0.1:8545`.
- Every documented command is written relative to the repo root.
- Bash 3.2 compatibility: no `${var,,}` / `${var^^}` (use `tr`), no `mapfile`, no associative
  arrays, and don't expand possibly-empty arrays under `set -u` (use newline-joined strings).
- Keep scripts `shellcheck`-clean.

## Testing

`test/e2e/run.sh` is an end-to-end test (needs Docker, `cast`, `forge`) that CI runs on every PR
(`.github/workflows/e2e.yml`); run it after touching any script. `test/e2e/certificate-to-move.sh`
is the one of `recovery-tx/certificate-to-move.sh` (same needs, same workflow); run it after touching
that script, `recovery-tx/run.sh`, the sandbox or `setup/fork.sh`. Besides them, verify changes with:

```bash
shellcheck $(git ls-files '*.sh')
for f in $(git ls-files '*.sh'); do bash -n "$f"; done
```

Then smoke-test behavior against a **plain local Anvil** (not the mainnet fork, which needs the
upstream RPC):

```bash
anvil --port 8611 --auto-impersonate &
export RPC_URL=http://127.0.0.1:8611 ETH_RPC_URL=http://127.0.0.1:8611
```

- Signing: create a throwaway keystore (`cast wallet import t --private-key <anvil-test-key>
  --unsafe-password pw --keystore-dir /tmp/ks`) and sign with `--keystore /tmp/ks/t --password pw`.
- Contract senders: `cast rpc anvil_setCode <addr> 0x00` + `anvil_setBalance`, then
  `cast send --unlocked --from <addr> ...`.
- Exercise the failure paths too: raw-key flag rejected, wrong `ADDRESS`, empty/forged
  `signatures.json` entries, missing EOA signature.
- `fork.sh` input validation: point `L2_RPC_URL` at a mock server returning a malformed
  `eth_blockNumber` result.

## Common Pitfalls

- `cast` reads `ETH_RPC_URL`, **not** `RPC_URL`. The scripts pass `--rpc-url "${RPC_URL}"`
  explicitly; ad-hoc `cast` calls in tests need `ETH_RPC_URL` or `--rpc-url`, otherwise they
  silently hit `localhost:8545`.
- `build-recovery.sh` needs `debug_traceTransaction` with callTracer `withLog` (the Anvil fork
  serves it).
- `fork.sh` refuses to start if the RPC's latest block isn't the halt block — that's intended, not
  a bug to work around.
- The date in the signed message is the signing day (UTC), so `--print-message` output should be
  signed the same day.

## Maintenance Matrix

|                                     When this changes…                                     |                                                                                                           Also update…                                                                                                           |
| :----------------------------------------------------------------------------------------: | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------: |
|                           `ownership-proof/message-template.txt`                           |                 `README.md` (Message format), `cases/_template/README.md` example entry, `verify-signature.sh` (assumes placeholder order address → case_hash → nonce → date), `case-hash.sh`, `sign-message.sh`                 |
|                            `sign-message.sh` flags or env vars                             |                                                                              `README.md`, `cases/_template/README.md`, `AGENTS.md` workflow section                                                                              |
|              `list-impersonated.sh` / `verify-signature.sh` checks or output               |                                                                             `cases/_template/README.md` step 4, `submission/SUBMIT.md`, `AGENTS.md`                                                                              |
|                                `fork.sh` behavior or output                                |                                                                           `README.md` (Running the shadow-fork), `submission/SUBMIT.md` fork-logs item                                                                           |
|                       `recovery-tx/impersonate-and-move.template.sh`                       |                                                                                          `cases/_template/move.sh` (keep them in sync)                                                                                           |
|            `recovery.json` fields (`validate-recovery.sh`, `build-recovery.sh`)            |                             `build-recovery.sh` and `validate-recovery.sh` (keep in sync), `cases/_template/README.md` step 2, `README.md`, `submission/SUBMIT.md`, `AGENTS.md` Repository Structure                             |
| `submission/prepare-submission.sh` / `verify-submission.sh` / `helpers/*` checks or output |                                                      `submission/SUBMIT.md` (contents table), `cases/_template/README.md` step 5, `test/e2e/run.sh` steps 8-10, `AGENTS.md`                                                       |
|                 `recovery-tx/certificate-to-move.sh` options or generated script                 |                                                   `README.md` (appendix section), `test/e2e/certificate-to-move.sh`, `test/e2e/README.md`, `AGENTS.md` Repository Structure                                                    |
|                              Files added/removed/implemented                               |                                                                                       `README.md` layout, `AGENTS.md` Repository Structure                                                                                       |
|                                  What stakeholders submit                                  |                                                           `submission/SUBMIT.md`, `cases/_template/README.md` step 5, `submission/helpers/` (package layout, manifest)                                                           |
