#/bin/bash

. ../common.bash gc

if [ $# -gt 0 ]; then
  ALL_TESTS="$*"
else
  ALL_TESTS=$(cat *.gc)
fi


function compile_gc_tests() {
    local SHARDING=80
    local target=$1
    shift

    # TODO: special-casing on smoke test size
    local micro="" smoke=""
    for t in "$@"; do
	case "$t" in
	    ../smoke/*) smoke="$smoke $t" ;;
	    *)          micro="$micro $t" ;;
	esac
    done

    RT_OPT="-rt.files=$RT_FILES"
    compile_gc_shard "$target" 4k $micro
    compile_gc_shard "$target" 256k $smoke
}

function compile_gc_shard() {
    local SHARDING=80
    local target=$1
    local sstack=$2
    shift 2
    if [ $# = 0 ]; then
	return 0
    fi

    local i=1
    while [ $i -le $# ]; do
	local args=${@:$i:$SHARDING}
        echo "TESTS=$args" > $T/compile-shard.$i
        echo CMD=$AENEAS_TEST -symbols -output=$T -target=$target-test -rt.tagged-refs -rt.gc -rt.gctables -rt.test-gc -rt.sttables -redef-field=RiGc.paranoid=true -verify-spills -set-exec=false -shadow-stack-size=$sstack -heap-size=10k "$RT_OPT" -multiple >> $T/compile-shard.$i
	run_v3c "" -symbols -output=$T -target=$target-test -rt.tagged-refs -rt.gc -rt.gctables -rt.test-gc -rt.sttables -redef-field=RiGc.paranoid=true -verify-spills -set-exec=false -shadow-stack-size=$sstack -heap-size=10k "$RT_OPT" -multiple $args
	i=$(($i + $SHARDING))
    done
}

# Run the tests on each engine configured for the target. WASI engines only have
# access to files under the current directory.
function run_wasm_int_test() {
    local runners=$(get_io_runners $target)
    if [ "$runners" = "" ]; then
	echo "${YELLOW}skipped${NORM}"
	return 0
    fi
    echo
    for runner in $runners; do
	local tname=${runner##*/run-}
	if [[ "$tname" =~ @wizeng ]]; then
	    continue # TODO: too slow
	fi
	print_status Running $tname Aeneas
	(cd $VIRGIL_LOC/test/core && $runner $T Aeneas.v3 -test -ra *.v3) | tee $T/Aeneas-gc.$tname.out | $PROGRESS
	if [ "${PIPESTATUS[*]}" != "0 0 0" ]; then
	    exit 1 # the engine may have failed without producing any test results
	fi
    done
}

function do_int_test() {
    T=$OUT/$target
    mkdir -p $T
    ALL=$T/compile.all.out
    rm -f $ALL

    # TODO: factor out helper function for is64 into common.bash
    if [[ "$target" =~ "x86-64" || "$target" =~ "arm64" ]]; then
        HEAP='-heap-size=65m' # 64-bit needs more heap
    else
        HEAP='-heap-size=32m'
    fi

    BEFORE=$V3C_OPTS
    V3C_OPTS="$V3C_OPTS $HEAP"
    QUIET_COMPILE=1
    compile_aeneas $AENEAS_TEST $OUT $target
    V3C_OPTS="$BEFORE"

    print_status Testing "$target $HEAP" Aeneas
    if [[ "$target" =~ ^wasm ]]; then
	run_wasm_int_test
    elif [ -x $CONFIG/run-$target ]; then
	$T/Aeneas -test -ra $VIRGIL_LOC/test/core/*.v3 | tee $T/Aeneas-gc.test.out | $PROGRESS
        fail_fast
    else
	echo "${YELLOW}skipped${NORM}"
    fi
}

function do_exe_test() {
    RT_FILES="$(get_rt_files $target) $(get_gc_files $target) ./TagUtils.v3"
    T=$OUT/$target
    mkdir -p $T
    C=$T/compile.out
    ALL=$T/compile.all.out
    rm -f $ALL

    print_compiling "$target" ""
    compile_gc_tests $target $TESTS | tee $T/compile.all.out | $PROGRESS
    fail_fast

    execute_target_tests $target
    fail_fast
}

function get_target_tests() {
    TAGGED_REF64_PATTERN="taggedRef.*_64.v3"
    TAGGED_REF32_PATTERN="taggedRef.*_32.v3"
    if [ "$target" = wasm ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF64_PATTERN)
    elif [ "$target" = x86-linux ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF64_PATTERN)
    elif [ "$target" = x86-darwin ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF64_PATTERN)
    elif [ "$target" = x86-64-linux ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF32_PATTERN)
    elif [ "$target" = x86-64-darwin ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF32_PATTERN)
    elif [ "$target" = arm64-linux ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF32_PATTERN)
    elif [ "$target" = arm64-darwin ]; then
        TESTS=$(ls $ALL_TESTS | grep -E -v $TAGGED_REF32_PATTERN)
    else
        TESTS=$ALL_TESTS
    fi
}

for target in $TEST_TARGETS; do
    get_target_tests 
    is_gc_target $target && do_exe_test || do_nothing
done

for target in $(get_io_targets); do
    get_target_tests 
    is_gc_target $target && do_int_test || do_nothing
done
