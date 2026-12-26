#!/usr/bin/env bash

# Tests of the compiler/runtime interface: each test supplies its own minimal
# RiRuntime and is compiled without the runtime in rt/.
. ../common.bash cirt

# Each test runs under every combination of these runtime flags. Options are
# given as V3C_OPTS, the defaults, the combination, then the test's .flags, so
# a test overrides a flag with e.g. -rt.gc=false.
CIRT_DEFAULTS=${CIRT_DEFAULTS:-"-heap-size=1m -stack-size=1m"}
CIRT_FLAGS=${CIRT_FLAGS:-"-rt.fp -rt.threads -rt.safepoints -rt.gc -rt.test-gc -rt.fastpath-alloc"}

function combinations() {
    local result=("")
    for f in $CIRT_FLAGS; do
	local next=()
	for c in "${result[@]}"; do
	    next+=("$c")
	    next+=("$c $f")
	done
	result=("${next[@]}")
    done
    for c in "${result[@]}"; do
	echo "$c"
    done
}

# Tests with the same .flags are compiled together, since launching the compiler
# can take longer than compiling a test.
function compile_tests() {
    local target=$1
    local cflags=$2
    shift 2
    local flags
    while IFS= read -r flags; do
	local tests=$(awk -F '\t' -v f="$flags" '$1 == f { print $2 }' $FLAGS_LIST)
	run_v3c "" -target=$target $CIRT_DEFAULTS $cflags $flags -output=$T -multiple $tests
    done < <(cut -f 1 $FLAGS_LIST | sort -u) 2>&1 | tee $T/compile.out
}

# Lists the flags of each test, a tab, and the test.
function list_flags() {
    for test in $@; do
	if [ -f $test.flags ]; then
	    printf "%s\t%s\n" "$(<$test.flags)" $test
	else
	    printf "\t%s\n" $test
	fi
    done
}

# The targets whose code generators implement the runtime interface tested here.
CIRT_TARGETS="x86-64-darwin x86-64-linux arm64-linux riscv64-linux"

for target in $TEST_TARGETS; do
    if [[ ! " $CIRT_TARGETS " =~ " $target " ]]; then
	continue
    fi
    if ! is_known_target $target; then
	continue
    fi
    TESTS=$(ls *.v3 $target/*.v3 2>/dev/null)
    mkdir -p $OUT/$target
    FLAGS_LIST=$OUT/$target/flags.txt
    list_flags $TESTS > $FLAGS_LIST
    runner=$CONFIG/run-$target
    if [ ! -x $runner ]; then
	runner=$(ls $CONFIG/run-$target@* 2>/dev/null | head -1)
    fi
    while read cflags <&3; do
	name=$(echo base $cflags | sed -e 's/-rt\.//g' -e 's/ /_/g')
	T=$OUT/$target/$name
	mkdir -p $T
	print_status Compiling "$target" "$cflags"
	compile_tests $target "$cflags" $TESTS | $PROGRESS
	fail_fast
	if [ -z "$runner" ]; then
	    print_status Running "$target" "$cflags"
	    echo "${YELLOW}skipped${NORM}"
	    continue
	fi
	print_status Running "$(basename $runner | sed "s/^run-//")" "$cflags"
	run_io_tests $target/$name $runner $TESTS | tee $T/run.out | $PROGRESS
	fail_fast
    done 3< <(combinations)
done
