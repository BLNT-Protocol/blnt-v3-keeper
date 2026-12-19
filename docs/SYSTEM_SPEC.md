# BLNT V3 Keeper System Specification

Status: Normative for this repository.

## 1. Purpose

The BLNT V3 keeper performs permissionless maintenance for the deployed BLNT
V3 emitter and explicitly configured lending pools. It pays transaction fees
but has no pool-admin authority, no contract-upgrade authority, and no
entitlement to user or protocol funds.

This specification defines the keeper's configuration, execution order,
submission conditions, failure handling, and safety boundaries. It describes
off-chain behavior only and does not modify the immutable BLNT V3 contract
specification.

## 2. Sources of truth and compatibility

For keeper behavior, sources of truth apply in this order:

1. This specification.
2. The deployed BLNT V3 contract interfaces and behavior.
3. `scripts/v3-pool-keeper.sh` and its tests or validation fixtures.
4. Operator documentation in `README.md`.

The keeper MUST remain compatible with the deployed V3 entry points it calls:

- pool `get_config()`;
- pool `get_reserve_list()`;
- pool `reconcile_loss(asset)`;
- pool `update_status()`;
- pool `gulp(asset)`;
- pool `gulp_emissions()`;
- emitter `get_backstop()`;
- emitter `cancel_swap_backstop()`; and
- backstop `distribute()`.

A contract change is outside this repository. A future contract version with
different behavior MUST use an explicitly versioned keeper path or a reviewed
compatibility change.

## 3. Trust and authority model

The keeper source account:

- MUST be used only as a fee payer and caller of permissionless methods;
- SHOULD hold only the balance needed for fees;
- MUST NOT be a pool-admin credential; and
- SHOULD be pinned with `BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY`.

Only one process SHOULD submit transactions from a source account at a time.
Operators MUST stop or isolate other keepers and manual submitters that use the
same account before starting a pass, unless sequence-number coordination is
provided externally.

The registry is trusted operator input. It selects the network and every
contract the keeper may invoke. The keeper MUST NOT discover additional pools
or protocol contracts automatically.

The configured RPC endpoint is a trusted availability dependency but not an
authority to bypass contract validation. Every state-changing call is
simulated through Stellar CLI before submission.

## 4. Configuration

### 4.1 Registry selection

`BLNT_KEEPER_REGISTRY` selects the registry. When absent, the keeper uses
`deployments/mainnet-v3-keeper.json` relative to the repository root.

The registry has this shape:

```json
{
  "schema_version": 1,
  "network": {
    "name": "Public Global Stellar Network",
    "passphrase": "Public Global Stellar Network ; September 2015",
    "rpc_url": "https://example-rpc.invalid"
  },
  "protocol": {
    "emitter": "C...",
    "backstop": "C..."
  },
  "gulp_reserve_surplus": false,
  "pools": [
    {
      "name": "Example",
      "address": "C...",
      "reward_zone_member": false
    }
  ]
}
```

The keeper MUST reject:

- a missing registry;
- a schema version other than `1`;
- an invalid emitter, backstop, pool, or reserve contract ID;
- an empty pool name;
- a non-boolean `reward_zone_member` value;
- a non-boolean `gulp_reserve_surplus` value; or
- a registry with no pools.

`gulp_reserve_surplus` is optional and MUST default to `false`. The mainnet
registry omits it and therefore uses the disabled default.

Pool entries are explicit operator choices. An incorrectly duplicated pool
can be processed more than once, so operators MUST review the registry before
deployment.

### 4.2 Runtime environment

| Variable | Meaning | Default |
| --- | --- | --- |
| `BLNT_KEEPER_REGISTRY` | Registry path | Repository mainnet registry |
| `BLNT_KEEPER_RPC_URL` | RPC override | Registry `network.rpc_url` |
| `BLNT_KEEPER_SOURCE_ACCOUNT` | Existing Stellar CLI identity name | None |
| `BLNT_KEEPER_CONFIG_DIR` | Stellar CLI configuration directory | Stellar CLI default |
| `BLNT_KEEPER_ACCOUNT_CONFIG` | Trusted account file | None |
| `BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY` | Required resolved public key | None |
| `BLNT_KEEPER_INCLUSION_FEE` | Stellar inclusion fee | `10000` |
| `BLNT_KEEPER_INTERVAL_SECONDS` | Continuous-run interval | `3600` |

The inclusion fee and interval MUST be positive decimal integers.

`BLNT_V3_KEEPER_ACCOUNT_CONFIG` and `BLEND_V3_KEEPER_ACCOUNT_CONFIG` are
compatibility aliases for `BLNT_KEEPER_ACCOUNT_CONFIG`. New deployments SHOULD
use the `BLNT_` name.

### 4.3 Identity modes

The keeper supports two identity modes.

In existing-identity mode:

- `BLNT_KEEPER_SOURCE_ACCOUNT` MUST name a resolvable Stellar CLI identity;
  and
- `BLNT_KEEPER_CONFIG_DIR` MAY select its CLI directory.

In account-file mode:

- `BLNT_KEEPER_ACCOUNT_CONFIG` MUST identify a trusted shell file defining
  `STELLAR_PUBLIC_KEY` and `STELLAR_SECRET_KEY`;
- `BLNT_KEEPER_CONFIG_DIR` MUST NOT also be set;
- both keys MUST have valid Stellar encodings;
- a configured expected public key MUST match `STELLAR_PUBLIC_KEY` before
  import;
- the secret MUST be imported into a fresh mode-700 temporary Stellar CLI
  directory;
- the imported identity MUST resolve to the configured public key before a
  pass; and
- the temporary directory MUST be removed on every normal or trapped exit.

Because account files are sourced by Bash, they are executable trusted input,
not passive data files. Operators MUST protect them as secrets and MUST NOT use
unreviewed files.

## 5. Commands

### 5.1 `plan`

`plan` MUST simulate one complete pass without submitting transactions. It
MUST report positive custody deficits, possible status transitions, optional
positive custody surpluses, and emissions readiness.

Independent plan simulations do not compose state. In particular, pool
emission-gulp simulations observe state before the separately simulated
backstop distribution.

An unexpected planning failure MUST terminate the command with a nonzero exit
status.

### 5.2 `once`

`once` MUST execute one complete pass and exit. It MUST return nonzero when any
unexpected pass operation fails, even when later independent operations were
attempted.

### 5.3 `run`

`run` MUST execute one pass immediately and then wait
`BLNT_KEEPER_INTERVAL_SECONDS` before each later pass.

Passes MUST NOT overlap. The next interval begins only after the prior pass
finishes.

An unexpected operation failure MUST be logged and retried on the next pass.
An identity-preflight failure is fatal to the process so an external
supervisor can restart or alert. `SIGINT` and `SIGTERM` MUST stop the scheduling
loop and interrupt its pending interval wait.

A service manager MAY keep the process alive, but it SHOULD NOT add a second
periodic schedule because the keeper already owns its interval loop.

## 6. Pass order

Every pass executes these stages in order:

1. Reserve custody-loss reconciliation.
2. Pool-status maintenance.
3. Optional reserve custody-surplus gulp.
4. Protocol and pool emissions maintenance.
5. Emitter queue maintenance.

The order is operational, not a claim that later stages depend on every prior
stage succeeding. In `once` and `run`, independent stages SHOULD continue after
an unexpected failure so one failure does not suppress all other maintenance.

## 7. Custody-loss reconciliation

For each configured pool, the keeper MUST obtain the current reserve list from
`get_reserve_list()`. The response MUST be a JSON array of contract-address
strings, and every address MUST pass contract-ID validation.

For every reserve, the keeper MUST simulate `reconcile_loss(asset)`.

- A zero result means custody is reconciled and MUST NOT be submitted.
- A positive integer result means a deficit is recognizable.
- Any other result is invalid.

In `once` and `run`, a positive simulation MUST be followed by a submission of
the same method. A positive submitted result is logged as reconciled. A zero
submitted result is an acceptable race in which another keeper reconciled
first. Any other submitted result is an unexpected failure.

## 8. Pool-status maintenance

For every configured pool, the keeper MUST read `get_config().status` and
accept only integer statuses from `0` through `6`.

The keeper MUST skip `update_status()` when the current status is:

- `4`, Admin Frozen; or
- `6`, Setup.

For every other status, the keeper MUST simulate `update_status()`.

- If the simulated status equals the current status, no transaction is
  submitted.
- If it differs, `once` and `run` MUST submit `update_status()`.
- Contract error `1204` is an acceptable race indicating the status became
  admin-blocked before simulation or submission.
- Every returned status MUST remain an integer from `0` through `6`.

## 9. Optional custody-surplus gulp

Reserve `gulp(asset)` maintenance MUST run only when the registry's
`gulp_reserve_surplus` value is `true`. Missing or `false` configuration MUST
skip the entire stage.

When enabled, the keeper MUST obtain and validate each configured pool's
reserve list and simulate `gulp(asset)` for every reserve.

- A zero result means no surplus and MUST NOT be submitted.
- A positive integer result MAY be submitted by `once` and `run`.
- Any other result is invalid.
- Contract error `1206` means the current pool status does not allow gulp and
  MUST be treated as a nonfatal skip.

After a positive simulation, a positive submission result is logged as
gulped. A zero submission result is an acceptable race in which another keeper
gulped first. This operation may be uneconomic for tiny rounding dust, which
is why it is disabled by default.

## 10. Emissions maintenance

If no configured pool has `reward_zone_member: true`, the keeper MUST skip all
emissions maintenance.

Otherwise, before any emissions submission, the keeper MUST:

1. call emitter `get_backstop()`;
2. validate the returned value as a contract ID; and
3. require it to equal the registry's configured backstop.

A mismatch MUST fail closed without emissions submissions.

The keeper then:

1. simulates and, outside `plan`, submits one backstop `distribute()` call; and
2. simulates and, outside `plan`, submits `gulp_emissions()` for each configured
   reward-zone pool.

Backstop `distribute()` contract error `1030` is an expected no-work or timing
condition. Pool `gulp_emissions()` contract errors `1034` and `1200` are
expected timing, no-work, or eligibility conditions. An expected error after
simulation or after a race at submission MUST be logged as a skip, not a pass
failure.

The registry's `reward_zone_member` marker is trusted operator configuration;
it is not automatic reward-zone discovery.

## 11. Emitter queue maintenance

Every pass MUST simulate emitter `cancel_swap_backstop()` after the other
maintenance stages and submit it only when the simulation succeeds. The
deployed emitter is the sole authority for whether its queue can be canceled;
the keeper MUST NOT apply an independent candidate allowlist or off-chain
balance policy.

- Contract error `1102` means no replacement is queued and MUST be treated as
  a nonfatal no-work result.
- Contract error `1105` means the queued candidate remains strictly qualified,
  correctly attested, and unexpired and MUST be treated as a nonfatal no-work
  result.
- A successful simulation means the queued candidate has lost its strict
  balance qualification, has lost its migration-token attestation, or the
  execution window has expired.

For a successful simulation, `plan` MUST report that cancellation is ready but
MUST NOT submit it. `once` and `run` MUST immediately submit
`cancel_swap_backstop()`. Contract error `1102` on submission is an acceptable
race in which another caller removed the queue first. Contract error `1105` on
submission is an acceptable race in which the candidate requalified before
submission. Any other simulation or submission failure is unexpected.

The hourly check is an operational mitigation for the immutable emitter's
snapshot-based candidate qualification. It provides repeated opportunities to
cancel a candidate that does not maintain qualification during the 31-day
queue and seven-day execution window, but it does not prove continuous token
ownership and cannot eliminate a transaction-ordering race with finalization.

## 12. Simulation, submission, and races

The keeper MUST NOT intentionally submit a state-changing maintenance call
unless its immediately preceding simulation indicates useful work or a ready
operation.

Simulation does not reserve state. Another keeper may submit first. The keeper
MUST handle documented zero results and expected contract errors after
simulation as benign races.

Command output is untrusted input. Numeric and status results MUST be parsed
strictly from the final nonempty output line. Malformed output MUST fail closed
and MUST NOT trigger submission.

## 13. RPC retry policy

Each Stellar CLI invocation MAY be attempted at most five times. Attempts
after the first wait two seconds.

Retries are permitted only for recognized transient transport or capacity
failures:

- connection errors;
- closed connections;
- timeouts;
- DNS errors;
- a full RPC preflight queue; or
- RPC server error `-32004`.

Contract errors and other deterministic failures MUST NOT be blindly retried
inside the same call.

## 14. Logging and secret handling

Operational logs MUST use UTC timestamps. Logs MAY contain contract IDs,
transaction hashes, result amounts, and public account IDs. They MUST NOT
contain secret keys or the contents of account files.

The repository MUST NOT track:

- account configuration files;
- Stellar secret keys or seed phrases;
- runtime logs;
- temporary CLI configuration directories; or
- transient operator state.

## 15. Safety invariants

Every implementation and change MUST preserve these invariants:

1. The keeper has no required pool-admin authority.
2. Pools and protocol contracts are selected only by explicit registry data.
3. Every submitted keeper operation has a successful preceding simulation.
4. Emitter queue cancellation is submitted only when the deployed emitter's
   simulation succeeds.
5. Zero custody deficits are never submitted.
6. Status updates are never submitted when simulation returns no transition.
7. Reserve gulp is disabled by default and zero surpluses are never submitted.
8. Emissions maintenance fails closed if the emitter targets an unexpected
   backstop.
9. Only configured reward-zone pools receive `gulp_emissions()` calls.
10. Invalid contract IDs, malformed results, and identity mismatches fail
   closed.
11. Continuous passes do not overlap.
12. Secrets are not logged or committed.

## 16. Out of scope

The keeper does not:

- publish or refresh oracle prices;
- create, fill, or delete auctions;
- discover pools or reward-zone membership;
- queue or execute emitter replacements, or invoke migration drops;
- submit user or backstop claims;
- change pool or reserve configuration;
- set admin-controlled statuses;
- hold or exercise pool-admin authority;
- monitor user health or initiate liquidation;
- replace an auctioneer or alerting system; or
- upgrade contracts.

## 17. Change and validation requirements

A behavior change MUST update this specification in the same change. A change
that could increase submitted transaction scope, enable a disabled operation,
or weaken validation MUST be called out explicitly during review.

At minimum, every change MUST pass:

```bash
make check
```

The validation suite MUST cover fatal identity loss and retry of a transient
pass failure without requiring network access.

Changes to live-network behavior SHOULD also be exercised with `plan` against
the intended registry. Executing `once`, starting `run`, or modifying a live
service requires explicit operator authorization.
