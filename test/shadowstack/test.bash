#!/usr/bin/env bash

. ../common.bash shadowstack

# run_case <name> <expected exit: ok|trap> <test> <compiler options> -- <program args>
function run_case() {
    local name=$1 expect=$2 test=$3 opts=""
    shift 3
    while [ "$1" != "--" ]; do
	opts="$opts $1"
	shift
    done
    shift

    local D=$T/$name
    mkdir -p $D
    trace_test_start "$name"
    if ! run_v3c $target $opts -output=$D $test.v3 > $D/compile.out 2>&1; then
	trace_test_fail $D/compile.out
	return
    fi
    for runner in $RUNNERS; do
	local P=$D/${runner##*/}
	V3C=$AENEAS_TEST $runner $D $test.v3 "$@" > $P.out 2> $P.err
	local code=$?
	if [ $expect = trap ]; then
	    if [ $code = 0 ] || ! grep -qi "out of bounds\|MEM_OUT_OF_BOUNDS\|MEMORY_OOB" $P.out $P.err; then
		echo "expected an out of bounds memory trap" > $P.diff
		trace_test_fail $P.diff
		return
	    fi
	elif [ $code != 0 ]; then
	    trace_test_fail $P.err
	    return
	elif ! diff $test.v3.out $P.out > $P.diff; then
	    trace_test_fail $P.diff
	    return
	fi
    done
    trace_test_ok
}

function run_cases() {
    trace_test_count 8
    run_case default       ok   recurse -heap-size=100k -- one 200
    run_case size_64k      ok   recurse -heap-size=100k -shadow-stack-size=64k -- one 200
    run_case size_unround  ok   recurse -heap-size=100000 -shadow-stack-size=70001 -- one 200
    run_case percent       ok   recurse -heap-size=1m -shadow-stack-percent=10 -- one 200
    run_case size_none     ok   small -heap-size=64k -shadow-stack-size=0 -- one
    run_case large_heap    ok   recurse -heap-size=800m -- one 200
    run_case overflow      trap recurse -heap-size=1m -shadow-stack-size=4k -- one 4000
    run_case overflow_64k  trap recurse -heap-size=4m -shadow-stack-size=64k -- one 6000
}

for target in $(get_io_targets); do
    if [[ "$target" != wasm-wave && "$target" != wasm-wasi1 ]]; then
	continue
    fi
    T=$OUT/$target
    mkdir -p $T
    RUNNERS=$(get_io_runners $target)
    print_status Running $target
    if [ "$RUNNERS" = "" ]; then
	echo "${YELLOW}skipped${NORM}"
	continue
    fi
    run_cases | tee $T/run.out | $PROGRESS
    fail_fast
done
