#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/v3-pool-keeper.sh
source "${ROOT_DIR}/scripts/v3-pool-keeper.sh"

TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blnt-v3-emitter-queue-guard.XXXXXX")"
CALL_LOG="${TEST_DIR}/calls.log"
KEEPER_LOG="${TEST_DIR}/keeper.log"
EMITTER_ID="CDSO6FQSBJ3U3AJHBNNLHHKSMKTTDDN3GLGF3KZTMXBFV7SVB43ZJERT"
SIMULATION_STATUS=1
SIMULATION_OUTPUT='Error(Contract, #1102)'
SUBMISSION_STATUS=0
SUBMISSION_OUTPUT='null'

cleanup_test() {
    rm -rf -- "${TEST_DIR}"
}

fail_test() {
    printf 'not ok - %s\n' "$*" >&2
    exit 1
}

reset_case() {
    : > "${CALL_LOG}"
    : > "${KEEPER_LOG}"
    SIMULATION_STATUS=1
    SIMULATION_OUTPUT='Error(Contract, #1102)'
    SUBMISSION_STATUS=0
    SUBMISSION_OUTPUT='null'
}

assert_calls() {
    local expected="$1" actual
    actual="$(cat "${CALL_LOG}")"
    [[ "${actual}" == "${expected}" ]] ||
        fail_test "unexpected calls: ${actual}"
}

assert_log_contains() {
    local pattern="$1"
    rg -q -- "${pattern}" "${KEEPER_LOG}" ||
        fail_test "keeper log did not contain: ${pattern}"
}

capture_invoke() {
    local send="$1" contract_id="$2" function_name="$3"

    printf '%s|%s|%s\n' "${send}" "${contract_id}" "${function_name}" >> "${CALL_LOG}"
    if [[ "${send}" == "no" ]]; then
        printf '%s' "${SIMULATION_OUTPUT}"
        return "${SIMULATION_STATUS}"
    fi
    printf '%s' "${SUBMISSION_OUTPUT}"
    return "${SUBMISSION_STATUS}"
}

note() {
    printf '%s\n' "$*" >> "${KEEPER_LOG}"
}

trap cleanup_test EXIT

reset_case
plan_emitter_queue_guard
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop"
assert_log_contains 'no queued swap'

reset_case
SIMULATION_OUTPUT='Error(Contract, #1105)'
plan_emitter_queue_guard
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop"
assert_log_contains 'queued swap cannot currently be canceled'

reset_case
SIMULATION_STATUS=0
SIMULATION_OUTPUT='null'
plan_emitter_queue_guard
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop"
assert_log_contains 'would cancel the queued swap'

reset_case
run_emitter_queue_guard
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop"
assert_log_contains 'no queued swap'

reset_case
SIMULATION_OUTPUT='Error(Contract, #1105)'
run_emitter_queue_guard
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop"
assert_log_contains 'queued swap cannot currently be canceled'

reset_case
SIMULATION_STATUS=0
SIMULATION_OUTPUT='null'
run_emitter_queue_guard
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop
yes|${EMITTER_ID}|cancel_swap_backstop"
assert_log_contains 'canceled queued swap'

reset_case
SIMULATION_STATUS=0
SIMULATION_OUTPUT='null'
SUBMISSION_STATUS=1
SUBMISSION_OUTPUT='Error(Contract, #1102)'
run_emitter_queue_guard
assert_log_contains 'another caller removed the queued swap first'

reset_case
SIMULATION_STATUS=0
SIMULATION_OUTPUT='null'
SUBMISSION_STATUS=1
SUBMISSION_OUTPUT='Error(Contract, #1105)'
run_emitter_queue_guard
assert_log_contains 'queued swap became non-cancellable before submission'

reset_case
SIMULATION_OUTPUT='unexpected simulation failure'
if run_emitter_queue_guard; then
    fail_test 'unexpected simulation failure was accepted'
fi
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop"

reset_case
SIMULATION_STATUS=0
SIMULATION_OUTPUT='null'
SUBMISSION_STATUS=1
SUBMISSION_OUTPUT='unexpected submission failure'
if run_emitter_queue_guard; then
    fail_test 'unexpected submission failure was accepted'
fi
assert_calls "no|${EMITTER_ID}|cancel_swap_backstop
yes|${EMITTER_ID}|cancel_swap_backstop"

printf 'ok - emitter queue guard skips absent and qualified queues\n'
printf 'ok - emitter queue guard submits only successful cancellation simulations\n'
printf 'ok - emitter queue guard tolerates documented submission races\n'
printf 'ok - emitter queue guard fails closed on unexpected errors\n'
