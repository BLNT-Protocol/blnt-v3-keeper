#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGISTRY="${BLNT_KEEPER_REGISTRY:-${ROOT_DIR}/deployments/mainnet-v3-keeper.json}"
ACCOUNT_CONFIG="${BLNT_KEEPER_ACCOUNT_CONFIG:-${BLNT_V3_KEEPER_ACCOUNT_CONFIG:-${BLEND_V3_KEEPER_ACCOUNT_CONFIG:-}}}"
SOURCE_ACCOUNT="${BLNT_KEEPER_SOURCE_ACCOUNT:-}"
CONFIG_DIR="${BLNT_KEEPER_CONFIG_DIR:-}"
EXPECTED_SOURCE_PUBLIC_KEY="${BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY:-}"
INCLUSION_FEE="${BLNT_KEEPER_INCLUSION_FEE:-10000}"
INTERVAL_SECONDS="${BLNT_KEEPER_INTERVAL_SECONDS:-3600}"
RESERVE_GULP_ENABLED=false
STOP_REQUESTED=0
SLEEP_PID=""
TEMP_CONFIG_DIR=""

usage() {
    cat <<'EOF'
Usage: scripts/v3-pool-keeper.sh COMMAND

Commands:
  plan  Simulate one complete keeper pass without mutation.
  once  Submit one keeper pass and exit.
  run   Run one pass immediately, then repeat every hour by default.
  help  Show this message.

Each pass simulates reconcile_loss(asset) for every reserve, update_status()
for every pool, and optionally gulp(asset) for every reserve. If at least one
configured pool is marked as a reward-zone member, it also checkpoints the V3
backstop's BLNT distribution and calls gulp_emissions() on those pools. Last,
it simulates cancel_swap_backstop() and submits only when cancellation is
available. Reserve gulp maintenance is disabled unless the registry explicitly
enables gulp_reserve_surplus.

Identity (choose one):
  BLNT_KEEPER_SOURCE_ACCOUNT  Existing Stellar CLI identity that pays fees
  BLNT_KEEPER_ACCOUNT_CONFIG  File defining STELLAR_PUBLIC_KEY and
                              STELLAR_SECRET_KEY; imported temporarily

Optional:
  BLNT_KEEPER_REGISTRY                    Keeper registry JSON
  BLNT_KEEPER_CONFIG_DIR                  Stellar CLI configuration directory;
                                           use only with an existing identity
  BLNT_KEEPER_RPC_URL                     Override the registry RPC endpoint
  BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY  Pin the fee-paying public key
  BLNT_KEEPER_INCLUSION_FEE               Inclusion fee; default 10000
  BLNT_KEEPER_INTERVAL_SECONDS            Continuous interval; default 3600

The source account invokes only permissionless maintenance methods and should
not hold the pool admin key. BLEND_V3_KEEPER_ACCOUNT_CONFIG is accepted as a
compatibility alias for the migration keeper's account-file configuration.
EOF
}

note() {
    printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
}

die() {
    note "error: $*"
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

require_contract_id() {
    local value="$1" label="$2"
    [[ "${value}" =~ ^C[A-Z2-7]{55}$ ]] || die "invalid ${label}: ${value}"
}

require_public_key() {
    local value="$1" label="$2"
    [[ "${value}" =~ ^G[A-Z2-7]{55}$ ]] || die "invalid ${label}: ${value}"
}

require_positive_integer() {
    local value="$1" label="$2"
    [[ "${value}" =~ ^[1-9][0-9]*$ ]] || die "${label} must be a positive integer"
}

cleanup_identity() {
    if [[ -n "${TEMP_CONFIG_DIR}" && -d "${TEMP_CONFIG_DIR}" ]]; then
        rm -rf -- "${TEMP_CONFIG_DIR}"
        TEMP_CONFIG_DIR=""
    fi
}

configure_source_identity() {
    local configured_public_key import_output

    if [[ -z "${ACCOUNT_CONFIG}" ]]; then
        [[ -n "${SOURCE_ACCOUNT}" ]] ||
            die "BLNT_KEEPER_SOURCE_ACCOUNT or BLNT_KEEPER_ACCOUNT_CONFIG is required"
        return
    fi

    [[ -z "${CONFIG_DIR}" ]] ||
        die "BLNT_KEEPER_CONFIG_DIR cannot be combined with BLNT_KEEPER_ACCOUNT_CONFIG"
    [[ -f "${ACCOUNT_CONFIG}" ]] || die "keeper account file not found: ${ACCOUNT_CONFIG}"
    # shellcheck disable=SC1090
    source "${ACCOUNT_CONFIG}"
    configured_public_key="${STELLAR_PUBLIC_KEY:-}"
    require_public_key "${configured_public_key}" "STELLAR_PUBLIC_KEY"
    [[ "${STELLAR_SECRET_KEY:-}" =~ ^S[A-Z2-7]{55}$ ]] ||
        die "keeper account file does not contain a valid STELLAR_SECRET_KEY"
    if [[ -n "${EXPECTED_SOURCE_PUBLIC_KEY}" &&
        "${configured_public_key}" != "${EXPECTED_SOURCE_PUBLIC_KEY}" ]]
    then
        die "keeper account file contains unexpected public key ${configured_public_key}"
    fi
    EXPECTED_SOURCE_PUBLIC_KEY="${configured_public_key}"
    SOURCE_ACCOUNT="${SOURCE_ACCOUNT:-blnt-v3-mainnet-keeper}"

    TEMP_CONFIG_DIR="$(mktemp -d \
        "${TMPDIR:-/tmp}/blnt-v3-pool-keeper.XXXXXX")" ||
        die "unable to create temporary Stellar CLI configuration directory"
    chmod 700 "${TEMP_CONFIG_DIR}" ||
        die "unable to protect temporary Stellar CLI configuration directory"
    if ! import_output="$(printf '%s\n' "${STELLAR_SECRET_KEY}" |
        stellar --config-dir "${TEMP_CONFIG_DIR}" keys add "${SOURCE_ACCOUNT}" \
            --secret-key 2>&1)"
    then
        unset STELLAR_SECRET_KEY
        die "unable to load the keeper identity: ${import_output}"
    fi
    unset STELLAR_SECRET_KEY
    CONFIG_DIR="${TEMP_CONFIG_DIR}"
    note "Loaded keeper account ${configured_public_key} from ${ACCOUNT_CONFIG}."
}

stellar_cli() {
    if [[ -n "${CONFIG_DIR}" ]]; then
        stellar --config-dir "${CONFIG_DIR}" "$@"
    else
        stellar "$@"
    fi
}

validate_source_identity() {
    local derived_public_key

    if ! derived_public_key="$(stellar_cli keys public-key "${SOURCE_ACCOUNT}" 2>&1)"; then
        note "Keeper source identity ${SOURCE_ACCOUNT} is unavailable: ${derived_public_key}"
        return 1
    fi
    if [[ -n "${EXPECTED_SOURCE_PUBLIC_KEY}" &&
        "${derived_public_key}" != "${EXPECTED_SOURCE_PUBLIC_KEY}" ]]
    then
        note "Keeper identity ${SOURCE_ACCOUNT} resolved to unexpected public key ${derived_public_key}."
        return 1
    fi
}

invoke() {
    local send="$1" contract_id="$2" function_name="$3"
    shift 3

    stellar_cli contract invoke \
        --id "${contract_id}" \
        --source-account "${SOURCE_ACCOUNT}" \
        --rpc-url "${RPC_URL}" \
        --network-passphrase "${NETWORK_PASSPHRASE}" \
        --inclusion-fee "${INCLUSION_FEE}" \
        --send "${send}" \
        -- "${function_name}" "$@"
}

capture_invoke() {
    local send="$1" contract_id="$2" function_name="$3" output status attempt
    shift 3

    for attempt in 1 2 3 4 5; do
        set +e
        output="$(invoke "${send}" "${contract_id}" "${function_name}" "$@" 2>&1)"
        status=$?
        set -e
        if (( status == 0 )); then
            printf '%s' "${output}"
            return 0
        fi
        if [[ "${output}" != *"client error (Connect)"* &&
            "${output}" != *"connection closed"* &&
            "${output}" != *"timed out"* &&
            "${output}" != *"dns error"* &&
            "${output}" != *"preflight queue full"* &&
            "${output}" != *"ServerError(-32004)"* ]]
        then
            break
        fi
        if (( attempt < 5 )); then
            sleep 2
        fi
    done
    printf '%s' "${output}"
    return "${status}"
}

is_contract_error() {
    local output="$1" code="$2"
    [[ "${output}" =~ \#${code}([^0-9]|$) ]]
}

is_expected_error() {
    local output="$1" code
    shift

    for code in "$@"; do
        if is_contract_error "${output}" "${code}"; then
            EXPECTED_ERROR_CODE="${code}"
            return 0
        fi
    done
    return 1
}

simulate_call() {
    local label="$1" contract_id="$2" function_name="$3" output

    if output="$(capture_invoke no "${contract_id}" "${function_name}")"; then
        note "${label}: ready (${output})"
        return 0
    fi
    printf '%s' "${output}"
    return 1
}

submit_call() {
    local label="$1" contract_id="$2" function_name="$3" output

    if output="$(capture_invoke yes "${contract_id}" "${function_name}")"; then
        note "${label}: submitted (${output})"
        return 0
    fi
    printf '%s' "${output}"
    return 1
}

plan_call() {
    local label="$1" contract_id="$2" function_name="$3" output
    shift 3

    if output="$(simulate_call "${label}" "${contract_id}" "${function_name}")"; then
        return 0
    fi
    if is_expected_error "${output}" "$@"; then
        note "${label}: not ready (contract error #${EXPECTED_ERROR_CODE})"
        return 0
    fi
    die "${label} simulation failed: ${output}"
}

run_call() {
    local label="$1" contract_id="$2" function_name="$3" output
    shift 3

    if ! output="$(simulate_call "${label}" "${contract_id}" "${function_name}")"; then
        if is_expected_error "${output}" "$@"; then
            note "${label}: skipped (contract error #${EXPECTED_ERROR_CODE})"
            return 0
        fi
        note "${label}: simulation failed: ${output}"
        return 1
    fi

    if ! output="$(submit_call "${label}" "${contract_id}" "${function_name}")"; then
        # Another permissionless keeper may win between simulation and submit.
        if is_expected_error "${output}" "$@"; then
            note "${label}: skipped after another keeper changed state (contract error #${EXPECTED_ERROR_CODE})"
            return 0
        fi
        note "${label}: submission failed: ${output}"
        return 1
    fi
    return 0
}

last_result_line() {
    printf '%s\n' "$1" | sed '/^[[:space:]]*$/d' | tail -n 1
}

is_zero_i128_result() {
    last_result_line "$1" | jq -e '
        (type == "number" and . == 0) or
        (type == "string" and . == "0")
    ' >/dev/null 2>&1
}

is_positive_i128_result() {
    last_result_line "$1" | jq -e '
        (type == "number" and . > 0) or
        (type == "string" and test("^[1-9][0-9]*$"))
    ' >/dev/null 2>&1
}

parse_status_result() {
    last_result_line "$1" | jq -er '
        if type == "number" then
            .
        elif type == "string" and test("^[0-6]$") then
            tonumber
        else
            error("invalid pool status")
        end |
        select(. >= 0 and . <= 6 and floor == .)
    '
}

read_pool_status() {
    local pool_id="$1" output status

    if ! output="$(capture_invoke no "${pool_id}" get_config)"; then
        printf '%s' "${output}"
        return 1
    fi
    if ! status="$(last_result_line "${output}" | jq -er '
        .status |
        if type == "number" then
            .
        elif type == "string" and test("^[0-6]$") then
            tonumber
        else
            error("invalid pool status")
        end |
        select(. >= 0 and . <= 6 and floor == .)
    ')"; then
        printf 'invalid pool config: %s' "${output}"
        return 1
    fi
    printf '%s' "${status}"
}

read_emitter_recipient() {
    local output recipient

    if ! output="$(capture_invoke no "${EMITTER_ID}" get_backstop)"; then
        note "read emitter recipient failed: ${output}"
        return 1
    fi
    if ! recipient="$(last_result_line "${output}" | jq -er 'select(type == "string")')"; then
        note "read emitter recipient returned an invalid address: ${output}"
        return 1
    fi
    if [[ ! "${recipient}" =~ ^C[A-Z2-7]{55}$ ]]; then
        note "read emitter recipient returned an invalid contract ID: ${recipient}"
        return 1
    fi
    printf '%s' "${recipient}"
}

plan_emitter_queue_guard() {
    local output

    if output="$(capture_invoke no "${EMITTER_ID}" cancel_swap_backstop)"; then
        note "Emitter queue maintenance: would cancel the queued swap."
        return 0
    fi
    if is_contract_error "${output}" 1102; then
        note "Emitter queue maintenance: no queued swap."
        return 0
    fi
    if is_contract_error "${output}" 1105; then
        note "Emitter queue maintenance: queued swap cannot currently be canceled."
        return 0
    fi
    die "emitter queue-guard simulation failed: ${output}"
}

run_emitter_queue_guard() {
    local output

    if ! output="$(capture_invoke no "${EMITTER_ID}" cancel_swap_backstop)"; then
        if is_contract_error "${output}" 1102; then
            note "Emitter queue maintenance: no queued swap."
            return 0
        fi
        if is_contract_error "${output}" 1105; then
            note "Emitter queue maintenance: queued swap cannot currently be canceled."
            return 0
        fi
        note "Emitter queue-guard simulation failed: ${output}"
        return 1
    fi

    note "Emitter queue maintenance: queued swap is cancellable; submitting cancellation."
    if output="$(capture_invoke yes "${EMITTER_ID}" cancel_swap_backstop)"; then
        note "Emitter queue maintenance: canceled queued swap (${output})."
        return 0
    fi
    if is_contract_error "${output}" 1102; then
        note "Emitter queue maintenance: another caller removed the queued swap first."
        return 0
    fi
    if is_contract_error "${output}" 1105; then
        note "Emitter queue maintenance: queued swap became non-cancellable before submission."
        return 0
    fi
    note "Emitter queue-guard submission failed: ${output}"
    return 1
}

read_reserve_assets() {
    local pool_id="$1" output result

    if ! output="$(capture_invoke no "${pool_id}" get_reserve_list)"; then
        printf '%s' "${output}"
        return 1
    fi
    result="$(last_result_line "${output}")"
    if ! printf '%s' "${result}" | jq -e '
        type == "array" and all(.[]; type == "string")
    ' >/dev/null 2>&1; then
        printf 'invalid reserve list: %s' "${output}"
        return 1
    fi
    printf '%s' "${result}" | jq -r '.[]'
}

plan_reconcile_losses() {
    local index asset assets output

    for index in "${!POOL_ADDRESSES[@]}"; do
        if ! assets="$(read_reserve_assets "${POOL_ADDRESSES[index]}")"; then
            die "${POOL_NAMES[index]} reserve-list simulation failed: ${assets}"
        fi
        while IFS= read -r asset; do
            [[ -n "${asset}" ]] || continue
            require_contract_id "${asset}" "reserve asset contract ID"
            if ! output="$(capture_invoke no \
                "${POOL_ADDRESSES[index]}" reconcile_loss --asset "${asset}")"; then
                die "${POOL_NAMES[index]} reserve ${asset} reconciliation simulation failed: ${output}"
            fi
            if is_zero_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: custody reconciled"
            elif is_positive_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: would reconcile $(last_result_line "${output}") base units"
            else
                die "${POOL_NAMES[index]} reserve ${asset} reconciliation returned an invalid amount: ${output}"
            fi
        done <<< "${assets}"
    done
}

run_reconcile_losses() {
    local index asset assets output failed=0

    for index in "${!POOL_ADDRESSES[@]}"; do
        if ! assets="$(read_reserve_assets "${POOL_ADDRESSES[index]}")"; then
            note "${POOL_NAMES[index]} reserve-list simulation failed: ${assets}"
            failed=1
            continue
        fi
        while IFS= read -r asset; do
            [[ -n "${asset}" ]] || continue
            require_contract_id "${asset}" "reserve asset contract ID"
            if ! output="$(capture_invoke no \
                "${POOL_ADDRESSES[index]}" reconcile_loss --asset "${asset}")"; then
                note "${POOL_NAMES[index]} reserve ${asset} reconciliation simulation failed: ${output}"
                failed=1
                continue
            fi
            if is_zero_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: custody reconciled"
                continue
            fi
            if ! is_positive_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset} reconciliation returned an invalid amount: ${output}"
                failed=1
                continue
            fi
            if ! output="$(capture_invoke yes \
                "${POOL_ADDRESSES[index]}" reconcile_loss --asset "${asset}")"; then
                note "${POOL_NAMES[index]} reserve ${asset} reconciliation submission failed: ${output}"
                failed=1
                continue
            fi
            if is_positive_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: reconciled $(last_result_line "${output}") base units"
            elif is_zero_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: another keeper reconciled first"
            else
                note "${POOL_NAMES[index]} reserve ${asset} reconciliation returned an invalid submitted amount: ${output}"
                failed=1
            fi
        done <<< "${assets}"
    done
    return "${failed}"
}

plan_reserve_gulps() {
    local index asset assets output

    for index in "${!POOL_ADDRESSES[@]}"; do
        if ! assets="$(read_reserve_assets "${POOL_ADDRESSES[index]}")"; then
            die "${POOL_NAMES[index]} reserve-list simulation failed: ${assets}"
        fi
        while IFS= read -r asset; do
            [[ -n "${asset}" ]] || continue
            require_contract_id "${asset}" "reserve asset contract ID"
            if ! output="$(capture_invoke no \
                "${POOL_ADDRESSES[index]}" gulp --asset "${asset}")"; then
                if is_contract_error "${output}" 1206; then
                    note "${POOL_NAMES[index]} reserve ${asset}: gulp unavailable at current pool status"
                    continue
                fi
                die "${POOL_NAMES[index]} reserve ${asset} gulp simulation failed: ${output}"
            fi
            if is_zero_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: no custody surplus"
            elif is_positive_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: would gulp $(last_result_line "${output}") base units"
            else
                die "${POOL_NAMES[index]} reserve ${asset} gulp returned an invalid amount: ${output}"
            fi
        done <<< "${assets}"
    done
}

run_reserve_gulps() {
    local index asset assets output failed=0

    for index in "${!POOL_ADDRESSES[@]}"; do
        if ! assets="$(read_reserve_assets "${POOL_ADDRESSES[index]}")"; then
            note "${POOL_NAMES[index]} reserve-list simulation failed: ${assets}"
            failed=1
            continue
        fi
        while IFS= read -r asset; do
            [[ -n "${asset}" ]] || continue
            require_contract_id "${asset}" "reserve asset contract ID"
            if ! output="$(capture_invoke no \
                "${POOL_ADDRESSES[index]}" gulp --asset "${asset}")"; then
                if is_contract_error "${output}" 1206; then
                    note "${POOL_NAMES[index]} reserve ${asset}: gulp unavailable at current pool status"
                    continue
                fi
                note "${POOL_NAMES[index]} reserve ${asset} gulp simulation failed: ${output}"
                failed=1
                continue
            fi
            if is_zero_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: no custody surplus"
                continue
            fi
            if ! is_positive_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset} gulp returned an invalid amount: ${output}"
                failed=1
                continue
            fi
            if ! output="$(capture_invoke yes \
                "${POOL_ADDRESSES[index]}" gulp --asset "${asset}")"; then
                if is_contract_error "${output}" 1206; then
                    note "${POOL_NAMES[index]} reserve ${asset}: pool status changed before gulp submission"
                    continue
                fi
                note "${POOL_NAMES[index]} reserve ${asset} gulp submission failed: ${output}"
                failed=1
                continue
            fi
            if is_positive_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: gulped $(last_result_line "${output}") base units"
            elif is_zero_i128_result "${output}"; then
                note "${POOL_NAMES[index]} reserve ${asset}: another keeper gulped first"
            else
                note "${POOL_NAMES[index]} reserve ${asset} gulp returned an invalid submitted amount: ${output}"
                failed=1
            fi
        done <<< "${assets}"
    done
    return "${failed}"
}

plan_status_updates() {
    local index current_status next_status output

    for index in "${!POOL_ADDRESSES[@]}"; do
        if ! current_status="$(read_pool_status "${POOL_ADDRESSES[index]}")"; then
            die "${POOL_NAMES[index]} status read failed: ${current_status}"
        fi
        if [[ "${current_status}" == "4" || "${current_status}" == "6" ]]; then
            note "${POOL_NAMES[index]} status ${current_status}: update_status is admin-blocked"
            continue
        fi
        if ! output="$(capture_invoke no "${POOL_ADDRESSES[index]}" update_status)"; then
            if is_contract_error "${output}" 1204; then
                note "${POOL_NAMES[index]} status changed to an admin-blocked state during planning"
                continue
            fi
            die "${POOL_NAMES[index]} update_status simulation failed: ${output}"
        fi
        if ! next_status="$(parse_status_result "${output}")"; then
            die "${POOL_NAMES[index]} update_status returned an invalid status: ${output}"
        fi
        if [[ "${next_status}" == "${current_status}" ]]; then
            note "${POOL_NAMES[index]} status ${current_status}: no update needed"
        else
            note "${POOL_NAMES[index]} status: would update ${current_status} -> ${next_status}"
        fi
    done
}

run_status_updates() {
    local index current_status next_status submitted_status output failed=0

    for index in "${!POOL_ADDRESSES[@]}"; do
        if ! current_status="$(read_pool_status "${POOL_ADDRESSES[index]}")"; then
            note "${POOL_NAMES[index]} status read failed: ${current_status}"
            failed=1
            continue
        fi
        if [[ "${current_status}" == "4" || "${current_status}" == "6" ]]; then
            note "${POOL_NAMES[index]} status ${current_status}: update_status is admin-blocked"
            continue
        fi
        if ! output="$(capture_invoke no "${POOL_ADDRESSES[index]}" update_status)"; then
            if is_contract_error "${output}" 1204; then
                note "${POOL_NAMES[index]} status changed to an admin-blocked state before simulation"
                continue
            fi
            note "${POOL_NAMES[index]} update_status simulation failed: ${output}"
            failed=1
            continue
        fi
        if ! next_status="$(parse_status_result "${output}")"; then
            note "${POOL_NAMES[index]} update_status returned an invalid simulated status: ${output}"
            failed=1
            continue
        fi
        if [[ "${next_status}" == "${current_status}" ]]; then
            note "${POOL_NAMES[index]} status ${current_status}: no update needed"
            continue
        fi

        if ! output="$(capture_invoke yes "${POOL_ADDRESSES[index]}" update_status)"; then
            if is_contract_error "${output}" 1204; then
                note "${POOL_NAMES[index]} status changed to an admin-blocked state before submission"
                continue
            fi
            note "${POOL_NAMES[index]} update_status submission failed: ${output}"
            failed=1
            continue
        fi
        if ! submitted_status="$(parse_status_result "${output}")"; then
            note "${POOL_NAMES[index]} update_status returned an invalid submitted status: ${output}"
            failed=1
            continue
        fi
        note "${POOL_NAMES[index]} status: updated ${current_status} -> ${submitted_status}"
    done
    return "${failed}"
}

load_configuration() {
    local schema_version pool_name pool_address reward_zone_member

    [[ -f "${REGISTRY}" ]] || die "keeper registry not found: ${REGISTRY}"
    if [[ -n "${CONFIG_DIR}" ]]; then
        [[ -d "${CONFIG_DIR}" ]] || die "Stellar config directory not found: ${CONFIG_DIR}"
    fi

    schema_version="$(jq -er '.schema_version' "${REGISTRY}")"
    [[ "${schema_version}" == "1" ]] || die "unsupported registry schema: ${schema_version}"
    NETWORK_PASSPHRASE="$(jq -er '.network.passphrase' "${REGISTRY}")"
    RPC_URL="${BLNT_KEEPER_RPC_URL:-$(jq -er '.network.rpc_url' "${REGISTRY}")}"
    EMITTER_ID="$(jq -er '.protocol.emitter' "${REGISTRY}")"
    BACKSTOP_ID="$(jq -er '.protocol.backstop' "${REGISTRY}")"
    RESERVE_GULP_ENABLED="$(jq -er '
        (.gulp_reserve_surplus // false) as $enabled |
        if ($enabled | type) == "boolean" then
            ($enabled | tostring)
        else
            error("gulp_reserve_surplus must be boolean")
        end
    ' "${REGISTRY}")"
    require_contract_id "${EMITTER_ID}" "emitter contract ID"
    require_contract_id "${BACKSTOP_ID}" "backstop contract ID"

    POOL_NAMES=()
    POOL_ADDRESSES=()
    POOL_REWARD_ZONE=()
    HAS_REWARD_ZONE_POOL=false
    while IFS=$'\t' read -r pool_name pool_address reward_zone_member; do
        [[ -n "${pool_name}" ]] || die "pool name must not be empty"
        require_contract_id "${pool_address}" "pool contract ID"
        [[ "${reward_zone_member}" == "true" || "${reward_zone_member}" == "false" ]] ||
            die "reward_zone_member for ${pool_name} must be boolean"
        POOL_NAMES+=("${pool_name}")
        POOL_ADDRESSES+=("${pool_address}")
        POOL_REWARD_ZONE+=("${reward_zone_member}")
        if [[ "${reward_zone_member}" == "true" ]]; then
            HAS_REWARD_ZONE_POOL=true
        fi
    done < <(jq -er '
        .pools[] |
        [.name, .address, (.reward_zone_member | tostring)] |
        @tsv
    ' "${REGISTRY}")
    (( ${#POOL_ADDRESSES[@]} > 0 )) || die "registry contains no pools"
}

plan_emissions() {
    local index recipient

    if [[ "${HAS_REWARD_ZONE_POOL}" != "true" ]]; then
        note "No configured reward-zone pools; emissions maintenance skipped."
        return 0
    fi
    recipient="$(read_emitter_recipient)" || die "cannot determine emitter recipient"
    [[ "${recipient}" == "${BACKSTOP_ID}" ]] ||
        die "emitter targets unexpected backstop ${recipient}"

    plan_call "checkpoint V3 emissions" "${BACKSTOP_ID}" distribute 1030
    for index in "${!POOL_ADDRESSES[@]}"; do
        if [[ "${POOL_REWARD_ZONE[index]}" == "true" ]]; then
            plan_call \
                "gulp ${POOL_NAMES[index]} pool ${POOL_ADDRESSES[index]}" \
                "${POOL_ADDRESSES[index]}" gulp_emissions 1034 1200
        fi
    done
    note "Plan only: pool gulp simulations use state before the simulated distribution."
}

run_emissions() {
    local index recipient failed=0

    if [[ "${HAS_REWARD_ZONE_POOL}" != "true" ]]; then
        note "No configured reward-zone pools; emissions maintenance skipped."
        return 0
    fi
    if ! recipient="$(read_emitter_recipient)"; then
        return 1
    fi
    if [[ "${recipient}" != "${BACKSTOP_ID}" ]]; then
        note "Emitter targets unexpected backstop ${recipient}; refusing emissions maintenance."
        return 1
    fi

    run_call "checkpoint V3 emissions" "${BACKSTOP_ID}" distribute 1030 || failed=1
    for index in "${!POOL_ADDRESSES[@]}"; do
        if [[ "${POOL_REWARD_ZONE[index]}" == "true" ]]; then
            run_call \
                "gulp ${POOL_NAMES[index]} pool ${POOL_ADDRESSES[index]}" \
                "${POOL_ADDRESSES[index]}" gulp_emissions 1034 1200 || failed=1
        fi
    done
    return "${failed}"
}

plan_pass() {
    note "Planning custody reconciliation for ${#POOL_ADDRESSES[@]} pool(s)."
    plan_reconcile_losses
    note "Planning permissionless status maintenance."
    plan_status_updates
    if [[ "${RESERVE_GULP_ENABLED}" == "true" ]]; then
        note "Planning reserve-surplus gulps."
        plan_reserve_gulps
    else
        note "Reserve-surplus gulp maintenance is disabled."
    fi
    plan_emissions
    note "Planning emitter queue maintenance."
    plan_emitter_queue_guard
}

run_pass() {
    local failed=0

    note "Starting custody reconciliation for ${#POOL_ADDRESSES[@]} pool(s)."
    run_reconcile_losses || failed=1
    note "Starting permissionless status maintenance."
    run_status_updates || failed=1
    if [[ "${RESERVE_GULP_ENABLED}" == "true" ]]; then
        note "Starting reserve-surplus gulps."
        run_reserve_gulps || failed=1
    else
        note "Reserve-surplus gulp maintenance is disabled."
    fi
    run_emissions || failed=1
    note "Starting emitter queue maintenance."
    run_emitter_queue_guard || failed=1
    if (( failed != 0 )); then
        note "Keeper pass completed with one or more unexpected failures."
        return 1
    fi
    note "Keeper pass completed successfully."
}

request_stop() {
    STOP_REQUESTED=1
    if [[ -n "${SLEEP_PID}" ]]; then
        kill "${SLEEP_PID}" 2>/dev/null || true
    fi
}

run_forever() {
    local pass_number=0

    trap request_stop INT TERM
    note "Keeper started; interval is ${INTERVAL_SECONDS} seconds."
    while (( STOP_REQUESTED == 0 )); do
        pass_number=$((pass_number + 1))
        note "Beginning scheduled pass ${pass_number}."
        if ! validate_source_identity; then
            note "Fatal keeper identity preflight failure; exiting for supervisor recovery."
            return 1
        fi
        if ! run_pass; then
            note "Scheduled pass ${pass_number} failed; retrying on the next interval."
        fi
        if (( STOP_REQUESTED != 0 )); then
            break
        fi
        note "Next pass begins in ${INTERVAL_SECONDS} seconds."
        sleep "${INTERVAL_SECONDS}" &
        SLEEP_PID=$!
        wait "${SLEEP_PID}" || true
        SLEEP_PID=""
    done
    note "Keeper stopped."
}

main() {
    local command="${1:-}"

    case "${command}" in
        plan|once|run) ;;
        help|-h|--help) usage; return ;;
        *) usage >&2; exit 2 ;;
    esac

    require_command date
    require_command jq
    require_command mktemp
    require_command sed
    require_command stellar
    trap cleanup_identity EXIT
    configure_source_identity
    require_positive_integer "${INCLUSION_FEE}" "BLNT_KEEPER_INCLUSION_FEE"
    require_positive_integer "${INTERVAL_SECONDS}" "BLNT_KEEPER_INTERVAL_SECONDS"
    if [[ -n "${EXPECTED_SOURCE_PUBLIC_KEY}" ]]; then
        require_public_key \
            "${EXPECTED_SOURCE_PUBLIC_KEY}" \
            "BLNT_KEEPER_EXPECTED_SOURCE_PUBLIC_KEY"
    fi
    load_configuration
    case "${command}" in
        plan)
            validate_source_identity || die "keeper identity preflight failed"
            plan_pass
            ;;
        once)
            validate_source_identity || die "keeper identity preflight failed"
            run_pass
            ;;
        run) run_forever ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
