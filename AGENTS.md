# Repository Instructions

These instructions apply to the entire repository.

## Mission

Maintain a conservative, permissionless operational keeper for the immutable
BLNT V3 emitter and explicitly configured lending pools. Prefer explicit
configuration, simulation before submission, strict parsing, bounded retries,
and fail-closed behavior.

This repository controls a live mainnet service in some checkouts. Treat every
runtime or configuration change as financial infrastructure work.

## Sources of truth

Read these before changing behavior:

1. `docs/SYSTEM_SPEC.md`
2. The deployed BLNT V3 interfaces and specifications in
   `BLNT-Protocol/blnt-contracts-v3`
3. `scripts/v3-pool-keeper.sh`
4. `README.md`

The system specification is normative for keeper behavior. Update it in the
same change as any behavior change. Do not invent a new contract policy in
off-chain code.

## Authority boundary

- The keeper must use permissionless contract methods only.
- The fee-paying identity must not be a pool-admin identity.
- Do not add contract upgrades, configuration changes, admin status changes,
  oracle publication, auction management, liquidations, or automatic pool
  discovery without a separately reviewed scope and specification.
- Preserve the explicit registry boundary for every contract invocation.
- Preserve `gulp_reserve_surplus` as disabled by default.

## Mainnet safety

- `plan` is read-only simulation.
- `once` and `run` can submit mainnet transactions. Do not execute them without
  explicit operator authorization.
- Do not load, unload, restart, or rewrite a service definition unless the user
  explicitly requests an operational change.
- Do not run a manual pass concurrently with a service using the same source
  account. Preserve one active sequence-number owner unless coordination is
  provided externally.
- A service manager may supervise the continuous keeper but must not add a
  second periodic schedule.
- Do not modify a script in place while a live Bash process is executing that
  checkout. Prepare and validate changes separately, then restart the service
  onto the reviewed revision.
- Before changing a live service, record its current program path and keep a
  recoverable service-definition backup.
- After a service change, verify its process path, first complete pass, default
  flags, and next scheduled interval before removing the old runtime.

## Credential handling

- Never commit or print secret keys, seed phrases, account files, or persistent
  Stellar CLI secret identities.
- Treat account files as executable trusted input because the keeper sources
  them with Bash.
- Keep secret-bearing files mode `600` or stricter and temporary CLI
  directories mode `700`.
- Pin production identities with
  `BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY`.
- Keep fee accounts minimally funded and separate from admin accounts.
- Do not commit `.conf`, `.env`, logs, runtime directories, or editor swap
  files.

## Shell implementation guardrails

- Retain `set -euo pipefail`.
- Quote expansions and use explicit validated paths.
- Avoid `eval`, dynamically constructed shell, and unbounded loops.
- Bound retries and retry only recognized transient failures.
- Parse Stellar CLI output strictly; malformed output must not reach a submit
  path.
- Submit emitter queue cancellation only after the deployed emitter simulates
  it successfully; treat contract errors `1102` and `1105` as no work.
- Simulate immediately before every state-changing submission.
- Submit reconciliation only for a positive deficit.
- Submit status maintenance only for an actual transition.
- Submit reserve gulp only when explicitly enabled and positive.
- Verify the emitter's current backstop before emissions maintenance.
- Treat documented race results as benign without broadening expected-error
  lists casually.
- Remove temporary credential directories on every normal or trapped exit.

## Registry rules

- Registry schema changes require a system-spec update.
- Reject invalid addresses and non-boolean flags.
- Missing optional booleans must retain their documented safe defaults.
- Do not silently discover or append pools.
- Review mainnet contract IDs against canonical deployment records before
  changing them.
- Keep secrets and mutable host paths out of registries.

## Development workflow

Before editing:

1. Inspect `git status` and preserve unrelated changes.
2. Determine whether the checkout is used by a running service.
3. Read the affected system-spec sections and implementation paths.
4. Identify changes that could submit more transactions or widen authority.

For behavior changes:

1. Update `docs/SYSTEM_SPEC.md`.
2. Add or update focused validation where practical.
3. Exercise malformed configuration and result parsing.
4. Verify disabled defaults, race behavior, fatal identity loss, and scheduled
   retry after transient pass failure.
5. Run `make check`.
6. Review the complete staged diff before committing.

For an authorized live deployment, run `plan` first when it materially tests
the change, deploy a reviewed commit, restart through the service manager, and
verify one complete pass.

## Required validation

At minimum, run:

```bash
make check
```

This checks Bash syntax, ShellCheck, registry JSON, registry schema version,
and local recovery behavior. Also run `plutil -lint` when changing the
LaunchAgent template.

Before pushing, verify that no secret-key-shaped value or credential file is
staged and that runtime files remain ignored.

## Repository hygiene

- Keep `main` deployable.
- Keep runtime logs and state under ignored directories.
- Use absolute paths only in local service definitions, never in committed
  operator-neutral templates.
- Preserve executable mode on keeper scripts.
- Do not commit, push, publish, change repository visibility, or alter external
  services unless explicitly authorized.
- Do not identify the keeper as a contract auditor, governance mechanism, or
  replacement for oracle, auctioneer, liquidation, and monitoring services.
