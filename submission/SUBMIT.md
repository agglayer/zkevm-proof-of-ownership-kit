# What to submit

**The `.tgz` that [`submission/prepare-submission.sh cases/<your-case-id>`](prepare-submission.sh)
writes** (`cases/<your-case-id>/<your-case-id>-<timestamp>.tgz`) — nothing else. Check it first
with [`submission/verify-submission.sh`](verify-submission.sh) (see below).

Email it to [`zkevm-claims@polygon.technology`](mailto:zkevm-claims@polygon.technology), with your
case reference (the support thread or case ID this submission relates to) in the subject line. If
`move.sh` impersonates a **contract** (it has no private key, so the EOA(s) that control it sign
instead), also explain in the email how they control it — e.g. which `owner()` / `getOwners()` call
returns them at the fork block. The package lists those contracts in `manifest.json`
(`contract_senders`).

## What is in the package

Laid out as `<case-id>/`:

| File | What it is |
| --- | --- |
| `recovery.json` | What you recover: one output per bridge call of `move.sh`, with the `BridgeEvent` fields (leaf type, origin, destination, amount, metadata), and an `origin_SC_funds` section listing each contract that held the funds with the tokens it bridged out and their totals. Generated from the `BridgeEvent`s. |
| `move.sh` | The simulated recovery that Polygon re-runs on its own fork. |
| `signatures.json` | One signature per EOA impersonated in `move.sh`, each over the fixed proof message, which includes a hash of `recovery.json` and `move.sh`, the nonce and the date: a signature only counts for those exact files. |
| `manifest.json` | What the run found: tx hashes, impersonated addresses, nonce, outputs, the bridge's balances before and after, whether it was a test fork, and the sha256 of every file. |
| `fork.log` | Full output of `setup/fork.sh`, with the halt block and its confirmation line. Informational: the verifier checks its own fork, not this file. |
| `run.log` | Output of `move.sh` on the fork. Informational, like `fork.log` (only its hash is checked). |
| `etherscan-links.txt` | Only if you put one in your case directory: links to signatures published at [etherscan.io/verifiedSignatures](https://etherscan.io/verifiedSignatures) instead of `sign-message.sh`. |

## Verifying a package

```bash
submission/verify-submission.sh <your-case-id>-<timestamp>.tgz
```

On receiving your submission, Polygon first **inspects it manually** (the email, `recovery.json`,
`move.sh` and who has to sign) before running anything. Only then does it run this same
script, which unpacks the `.tgz`, checks the file hashes in `manifest.json`, re-runs `move.sh`
on a fresh fork, checks that it gives exactly `recovery.json`, derives the impersonated addresses,
verifies every signature and compares all of it with `manifest.json`. The packaged `move.sh`
runs inside a sandbox container that can only reach the fork (no internet, nothing of your
machine), the same one `prepare-submission.sh` uses.

Passing the script is necessary, not sufficient: the manual inspection can still send a
submission back, e.g. when the explanation of how the EOAs control an impersonated contract
is missing or does not hold up. When `move.sh` impersonates a contract (a multisig, an owner
contract), the script cannot prove who controls it: it ends with `MANUAL REVIEW REQUIRED` and exit
code 3 instead of `VERIFIED` (0). Impersonating the locked contract itself is refused outright.
The same happens when an EOA feeds its own ETH or wrapped tokens into `move.sh` (`eoa_funding` in
the manifest): explain in the email why, and that the outputs are paid with the contracts' funds.

## Why every signature is mandatory

Impersonation on a shadow-fork proves nothing about real-world control — anyone can
impersonate any address on a fork they run locally. Recovery certificates are only
generated after every required signature is submitted and independently verified.
Incomplete submissions (missing a signer, mismatched nonce/date, wrong message format)
will be sent back for correction before any certificate work begins.
