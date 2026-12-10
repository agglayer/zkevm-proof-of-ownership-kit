# End-to-end test

`test/e2e/run.sh` exercises the whole kit against a throwaway chain, with public test keys only:

1. starts `geth --dev` in Docker (stand-in for the halted zkEVM mainnet);
2. deploys `MockBridge.sol` (stand-in for the zkEVM bridge: same `bridgeAsset` / `bridgeMessage` /
   `networkID` / `getTokenWrappedAddress` and `BridgeEvent`, passed to the scripts as the test-only
   `BRIDGE_ADDRESS`; plus `fakeBridgeEvent`, which emits without taking funds, for a negative case),
   two `MockERC20`s (one native to the chain, one registered as the wrapped version of a network-0
   token) and `Vault.sol` (owner-only `execute`), and funds the vault with 5 ETH and both tokens;
3. records the stable head block (geth --dev only mines on txs, so the head stays put);
4. starts `setup/fork.sh` (anvil in Docker) with `L2_RPC_URL` = geth and `FORK_BLOCK` = that block;
5. builds a temporary case from `cases/_template`, whose `move.sh` impersonates the owner and makes
   the vault call `bridgeAsset` (4 ETH to network 0) and `bridgeMessage`; runs it with
   `recovery-tx/run.sh` and builds `recovery.json` (two outputs) with `recovery-tx/build-recovery.sh`;
   then checks that `validate-recovery.sh` refuses broken variants of it (version, missing/unknown
   fields, leaf type, network, amount, address, metadata, the origin_SC_funds section and its totals, uint32 range,
   and what aggkit refuses as an exit: a Transfer of 0, a Message without data, a placeholder destination,
   two identical exits);
6. signs with the owner (and the destination, an extra valid signature; temporary keystore), then checks with
   `recovery-tx/list-impersonated.sh --signatures` and `ownership-proof/verify-signature.sh`;
7. checks that a tampered signature does not verify;
8. stops that fork and runs `submission/prepare-submission.sh` (`--allow-test-fork`), which starts its own
   fork from geth,
   then unpacks the `.tgz` and checks `manifest.json`, the file hashes and the signatures. A case
   without `recovery.json` gets it written from `move.sh` (identical to step 5's), and a case driven
   by impersonating a contract (nobody signs) is packaged too, as is one where the vault withdraws to the
   owner and the owner calls the bridge, and one that bridges a wrapped token (burned) and a
   `bridgeMessage` carrying ETH, checking both kinds of balance in the manifest. Bridging a token
   native to the chain is refused. `origin_SC_funds` is checked in each, resolved per bridge call
   when two vaults lose ETH, and refused when no contract paid, when a contract is credited more
   than it lost, or when a bridge call's chain reaches none of several contracts. A `move.sh` that
   bridges the same amount twice to one wallet is refused before signing (one leaf twice), and one where
   the owner feeds 1 ETH of its own into a contract lists it in `eoa_funding`.

9. runs `submission/verify-submission.sh` on the `.tgz` (it starts its own fork), which unpacks it,
   re-runs `move.sh`, checks that it gives `recovery.json`, the impersonated addresses and the signatures, and compares
   them with `manifest.json`. The `eoa_funding` package ends with exit code 3 (manual review), and a
   manifest that hides it is refused.

10. runs `submission/verify.sh` with `STATE_URI` pointing at a local archive of two runs (the plain
    fork, and the fork after two more deposits) in the `exit_certificate` layout (`zstd` objects,
    `archive-manifest.json` with `info.tool` `exit_certificate`, the state at
    `metafiles/anvil-state.json`): it must pick the latest run, write `recovery-verify.json` (the packaged
    `recovery.json` with deposit counts moved by 2 and the case hash) and an `anvil-state-<first 8 bytes of the case hash>.json` that loads
    back with the deposits and funds of `move.sh`. An incomplete latest run (no manifest) and a dump that
    differs from its manifest are refused. The state `verify.sh` wrote, archived as run 3, is where the
    next package starts (deposit counts following). A run left without manifest (an upload that died)
    stops `verify.sh`; `--skip-incomplete-runs` uses the run before it. `--state` with run 2's object
    starts from run 2 instead of the latest (deposit counts following run 2); an object the run's
    manifest does not list, a URI without a height folder and `--state` with `--no-previous-state` are
    refused. A package whose `move.sh`
    impersonates a contract only on the archived state (its senders differ from the package's) is
    refused. On an empty archive `--no-previous-state` runs on the plain fork and writes nothing to the
    archive; an empty archive without it and `--no-previous-state` on an archive with runs are
    refused.

Negative cases: non-owner `execute` reverts; missing owner signature makes `list-impersonated.sh`
fail; `sign-message.sh` rejects `--private-key`; a forged signature does not verify; `prepare-submission.sh`
refuses a non-standard fork (another `L2_RPC_URL`, `FORK_BLOCK`) without `--allow-test-fork`, a `recovery.json` that
differs from what `move.sh` bridges, a `BridgeEvent` the bridge did not back with funds (balance check), a
`bridgeAsset` to a network other than 0, a `move.sh` that never calls the bridge, a missing owner signature (printing the command to sign) and
running while something already answers on the fork port, a `move.sh` that tries to edit the state
with `anvil_setBalance` (the sandbox only allows an RPC allowlist) and a tx still pending when `move.sh` exits; `verify-submission.sh` refuses a test package without `--allow-test-fork`,
a file changed after packaging, a manifest that differs from a fresh run (nonce, balances) and a path-traversal entry.

Everything (containers, temp dirs, fork process) is removed on exit, also on failure. Nothing is
written to the repo.

## `certificate-to-move.sh`

`test/e2e/certificate-to-move.sh` tests `recovery-tx/certificate-to-move.sh` on its own throwaway
chain (anvil in Docker) with `MockBridge.sol`, a stand-in for the zkEVM bridge with the same exit
tree:

1. deploys the mock bridge, a wrapped token and a token of the L2 itself, funds the holders and makes
   one bridge (so the certificate's exits start at the deposit count 1);
2. writes a certificate with 7 exits — ETH, the wrapped token, the L2 token, a `Message` with ETH and
   one without, and an ETH and a wrapped-token exit of an address that holds nothing (`--fund`) — and
   computes the expected exit root itself, from the certificate's fields;
3. generates `move.sh` (twice, with the raw metadata in the two accepted formats: same output) and
   replays it with `recovery-tx/run.sh` on a fork: deposit counts 1..7, `getRoot()` equal to the
   expected root, the holders' balances spent, the funded address back to nothing, the senders as
   `list-impersonated.sh` sees them;
4. dumps the fork's state (`anvil_dumpState`) and starts a fork that loads it (`LOAD_STATE`, as
   `submission/verify.sh` does): it starts with the 8 deposits and the same exit root.

Negative cases: a `Message` without its raw metadata, a metadata that does not hash to the
certificate's value or is not aligned, `--fund` for a token of the L2, a field with shell code in it,
a field (a `Transfer`'s metadata, a raw `--metadata` entry) with a newline that carries a fake exit
(refused, nothing written); on the fork, an exit whose sender does not hold the funds (no `--fund`), a
certificate with another `prev_local_exit_root` (fails before any transaction) or another
`new_local_exit_root`, and a second replay on the same fork.

Optional env: `ANVIL_IMAGE`, `CHAIN_PORT` (18555), `ANVIL_PORT` (18556), `E2E_WORKDIR`, `E2E_KEEP`.

## Run locally

Linux only for now: the script uses GNU `tar --transform` and `sha256sum` (macOS needs `gtar` and `coreutils`).

Needs `docker` (daemon running), Foundry (`cast`, `forge`), `curl`, `jq`. From the repo root:

```bash
test/e2e/run.sh
test/e2e/certificate-to-move.sh
```

Optional env: `GETH_IMAGE`, `GETH_PORT` (18545), `ANVIL_PORT` (18546), `E2E_WORKDIR` +
`E2E_KEEP=1` to keep `fork.log` / `geth.log`. The first run downloads the geth image and solc 0.8.24.

## CI

`.github/workflows/e2e.yml` runs both on pull requests and pushes to `main`, and uploads `fork.log`
and `geth.log` as an artifact if it fails.

## Extending

New steps go before the final `E2E PASSED`. Variables available there: `PKG` (the `.tgz`), `PKG_DIR`
(unpacked), `CASE_DIR`, `SIGS`, `VAULT`, `BRIDGE`, `OWNER`, `DEST`, `RPC_URL`, `WORKDIR`; helpers `step`, `fail`,
`expect_fail`, `bridge_calls` / `write_move` (a `move.sh`), `pkg` (prepare-submission.sh), `verify` (verify-submission.sh), and `start_test_fork` / `stop_test_fork` / `vfy` (verify.sh).
