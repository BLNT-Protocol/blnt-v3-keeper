# BLNT V3 Keeper

Permissionless operational maintenance for the deployed BLNT V3 emitter and
explicitly configured lending pools. The keeper does not hold a pool-admin key
and does not upgrade or otherwise control the immutable V3 contracts.

Keeper behavior is defined by the
[system specification](docs/SYSTEM_SPEC.md).

## Maintenance performed

Each pass:

1. Simulates `reconcile_loss(asset)` for every configured reserve and submits
   only positive custody deficits.
2. Simulates `update_status()` for every configured pool and submits only
   status transitions.
3. Optionally simulates `gulp(asset)` for every configured reserve and submits
   only positive custody surpluses. This is disabled by default.
4. If any configured pool is marked as a reward-zone member, calls
   `backstop.distribute()` once and `pool.gulp_emissions()` for each marked
   pool. Expected timing and no-work errors are skipped.
5. Simulates emitter `cancel_swap_backstop()` and submits only when the queued
   swap can be canceled.

The hourly queue check provides repeated opportunities during the 31-day queue
to cancel a candidate that no longer qualifies.

## Requirements

- Bash
- Stellar CLI
- `jq`
- `rg`
- `sed`
- `shellcheck` for local validation

Run the local checks with:

```bash
make check
```

## Registry

The default registry is
[`deployments/mainnet-v3-keeper.json`](deployments/mainnet-v3-keeper.json).
It identifies the network, emitter, backstop, and pools serviced by the
keeper. It is an explicit operator registry, not a pool-discovery service.

Reserve-surplus gulp maintenance is disabled when `gulp_reserve_surplus` is
absent or `false`. Enable it explicitly only when desired:

```json
{
  "gulp_reserve_surplus": true
}
```

Use `BLNT_KEEPER_REGISTRY` to select another registry.

## Keeper identity

The fee-paying account invokes only permissionless methods and should not hold
the pool-admin key. Supply either:

- `BLNT_KEEPER_SOURCE_ACCOUNT`, naming an existing Stellar CLI identity, with
  optional `BLNT_KEEPER_CONFIG_DIR`; or
- `BLNT_KEEPER_ACCOUNT_CONFIG`, naming a file that defines
  `STELLAR_PUBLIC_KEY` and `STELLAR_SECRET_KEY`.

Account-file mode validates the values, imports the secret into a temporary
mode-700 Stellar CLI configuration, and removes it when the keeper exits.
Set `BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY` to pin the expected fee-paying
account.

## Running

Preview one pass without mutation:

```bash
BLNT_KEEPER_ACCOUNT_CONFIG=/secure/path/mainnet.conf \
BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY=G... \
  ./scripts/v3-pool-keeper.sh plan
```

Submit one pass:

```bash
BLNT_KEEPER_ACCOUNT_CONFIG=/secure/path/mainnet.conf \
BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY=G... \
  ./scripts/v3-pool-keeper.sh once
```

Run continuously, once per hour by default:

```bash
BLNT_KEEPER_ACCOUNT_CONFIG=/secure/path/mainnet.conf \
BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY=G... \
  ./scripts/v3-pool-keeper.sh run
```

The interval and inclusion fee can be changed with
`BLNT_KEEPER_INTERVAL_SECONDS` and `BLNT_KEEPER_INCLUSION_FEE`.

## One-time reserve gulp

To enable reserve gulp for one complete pass without changing the persistent
registry, create a temporary registry and run `once` against it:

```bash
one_time_registry="$(mktemp /tmp/blnt-v3-keeper.XXXXXX)"
trap 'rm -f "${one_time_registry}"' EXIT

jq '.gulp_reserve_surplus = true' \
  deployments/mainnet-v3-keeper.json > "${one_time_registry}"

BLNT_KEEPER_REGISTRY="${one_time_registry}" \
BLNT_KEEPER_ACCOUNT_CONFIG=/secure/path/mainnet.conf \
BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY=G... \
  ./scripts/v3-pool-keeper.sh once
```

`once` performs a complete keeper pass, including reconciliation, status, and
emissions maintenance; it is not a gulp-only command.

## macOS LaunchAgent

[`launchd/trade.blnt.v3-mainnet-keeper.plist.example`](launchd/trade.blnt.v3-mainnet-keeper.plist.example)
is a template for running the keeper as a user LaunchAgent. Replace every
placeholder with an absolute local path or public key, create the configured
runtime-log directory, validate the plist with `plutil -lint`, and then load
it with `launchctl bootstrap`.

## License

Licensed under the GNU Affero General Public License v3.0. See [LICENSE](LICENSE).
