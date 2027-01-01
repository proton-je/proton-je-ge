#!/bin/sh
# Run the SPIN/Promela models in verification/promela for the fixed patches
# and for the unfixed/old variants.  Needs SPIN 6.x (default: "spin" in PATH)
# and a C compiler (default: cc).
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SPIN=${SPIN:-spin}
CC=${CC:-cc}
model_dir=$here/promela
work=$(mktemp -d "${TMPDIR:-/tmp}/proton-je-spin.XXXXXX")
trap 'rm -rf "$work"' EXIT

failures=0

run_case()
{
    name=$1
    model=$2
    flags=$3
    claim=$4
    expect_fail=$5   # 0: expect no error, 1: expect an error

    dir=$work/$name
    mkdir -p "$dir"
    cp "$model_dir/$model" "$dir/"
    (
        cd "$dir"
        $SPIN -a $flags "$model" > spin.log 2>&1
        $CC -O2 -o pan pan.c > cc.log 2>&1
        if [ -n "$claim" ]; then
            timeout 60 ./pan -a -N "$claim" -m50000 > pan.log 2>&1 || true
        else
            timeout 60 ./pan -a -m50000 > pan.log 2>&1 || true
        fi
    )

    errors=$(sed -n 's/.*errors: \([0-9][0-9]*\).*/\1/p' "$dir/pan.log" | tail -1)
    if [ -z "$errors" ]; then
        echo "FAIL  $name: pan produced no result"
        sed 's/^/    /' "$dir/cc.log" "$dir/pan.log" 2>/dev/null | tail -20
        failures=$((failures + 1))
        return
    fi

    if [ "$expect_fail" = 0 ]; then
        if [ "$errors" = 0 ]; then
            echo "ok    $name: 0 errors"
        else
            echo "FAIL  $name: expected 0 errors, got $errors"
            failures=$((failures + 1))
        fi
    else
        if [ "$errors" != 0 ]; then
            echo "ok    $name: counterexample found ($errors error(s) as expected)"
        else
            echo "FAIL  $name: expected a counterexample, got 0 errors"
            failures=$((failures + 1))
        fi
    fi
}

# Stale thread alert (bug 60523)
run_case stale-fixed-no-alert        stale_alert.pml "" no_stale_alert 0
run_case stale-fixed-progress        stale_alert.pml "" wake_progress 0
run_case stale-old-no-alert          stale_alert.pml "-DNO_PATCH2" no_stale_alert 1
run_case stale-old-progress          stale_alert.pml "-DNO_PATCH2" wake_progress 1

# ntsync in-process mutex abandonment (bugs 60417 and 60524)
run_case mutex-fixed-cached-safety   ntsync_mutex.pml "" safety 0
run_case mutex-fixed-cached-handoff  ntsync_mutex.pml "" eventual_handoff 0
run_case mutex-fixed-uncached-safety ntsync_mutex.pml "-DUNCACHED" safety 0
run_case mutex-fixed-uncached-handoff ntsync_mutex.pml "-DUNCACHED" eventual_handoff 0
run_case mutex-old-uncached-safety   ntsync_mutex.pml "-DOLD_CLOSE_KEEP -DUNCACHED" safety 1
run_case mutex-old-uncached-handoff  ntsync_mutex.pml "-DOLD_CLOSE_KEEP -DUNCACHED" eventual_handoff 1
run_case mutex-no-patch5-safety      ntsync_mutex.pml "-DNO_PATCH5" safety 1
run_case mutex-no-patch4-safety      ntsync_mutex.pml "-DNO_PATCH4" safety 1
run_case mutex-cleanup-fixed-records ntsync_cleanup.pml "" no_records_after_all_dead 0
run_case mutex-cleanup-fixed-dead    ntsync_cleanup.pml "" no_dead_user_records 0
run_case mutex-cleanup-old-records   ntsync_cleanup.pml "-DNO_TID_CLEANUP" no_records_after_all_dead 1

# Killed thread stack queue (bug 60712)
run_case killed-fixed-safety         killed_threads.pml "" no_double_queue_or_free 0
run_case killed-fixed-liveness       killed_threads.pml "" all_killed_freed 0
run_case killed-old-safety           killed_threads.pml "-DOLD_QUEUE" no_double_queue_or_free 1

# receive_fd stale status (bug 60672)
run_case request-status-fixed        request_status.pml "" reply_is_success 0
run_case request-status-old          request_status.pml "-DNO_PATCH10" reply_is_success 1

# winewayland presenter promotion (patch 12)
run_case presenter-fixed             presenter.pml "" one_owner 0
run_case presenter-old               presenter.pml "-DNO_PATCH12" one_owner 1

if [ "$failures" -ne 0 ]; then
    echo "$failures case(s) failed"
    exit 1
fi
echo "all cases passed"