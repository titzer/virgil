#!/usr/bin/env bash

. ../common.bash spill

# Checks the placement of saves and restores around calls and allocations, for each -spill-stress mode.
STRESS_MODES=${STRESS_MODES:="0 1 2"}

if [ $# -gt 0 ]; then
    TESTS="$*"
else
    TESTS=$(ls ../gc/spill_*.v3 ../gc/forcegc0[012].v3 ../gc/shadow_stack_livepoint*.v3 ../regalloc/{call,pressure}_*.v3)
fi

# Verifies the placement in every method of the compiler, without running it.
function verify_aeneas() {
    local io_target=$target rt_opts=
    if [ "$target" = wasm ]; then
	io_target=wasm-wave
    fi
    if [[ "$target" =~ ^x86-64 ]]; then
	rt_opts="-rt.threads -rt.safepoints" # adds register maps
    fi
    print_status Verifying "$target stress=$mode" Aeneas
    QUIET_COMPILE=1
    V3C_OPTS="$V3C_OPTS $OPTS $rt_opts -shadow-stack-size=1m" compile_aeneas $AENEAS_TEST $OUT/aeneas.$mode $io_target > $T/verify.$mode.out 2>&1
    check_no_red $? $T/verify.$mode.out
}

function compile_spill_tests() {
    local rt_files="$(get_rt_files $target) $(get_gc_files $target)"
    run_v3c "" $OPTS -rt.gc -rt.gctables -rt.test-gc -rt.sttables -redef-field=RiGc.paranoid=true -shadow-stack-size=4k -heap-size=10k -set-exec=false -target=$target-test -output=$T "-rt.files=$rt_files" -multiple $TESTS
}

for target in $TEST_TARGETS; do
    is_gc_target $target || continue
    T=$OUT/$target
    mkdir -p $T
    for mode in $STRESS_MODES; do
	OPTS="-O2 -verify-spills -spill-stress=$mode" # global register allocation needs -O2
	(verify_aeneas) || exit $?
	print_status Compiling "$target stress=$mode"
	compile_spill_tests | tee $T/compile.$mode.out | $PROGRESS
	fail_fast
	execute_target_tests $target
	fail_fast
    done
done
