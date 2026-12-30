#!/usr/bin/env bash

. ../common.bash annotations

LANG_OPTS="-lang:annotations -lang:open-types -lang:descriptors -lang:read-only-arrays"
V3C_OPTS="$V3C_OPTS $LANG_OPTS"

# Check the implicit annotations that -print-vst and -print-vst-extra show for ./print/*.v3
function do_print_tests() {
	local V3C_OPTS="$LANG_OPTS"	# others can change what is printed, e.g. -unbox-variants
	cd print
	print_status Print ""
	rm -f $OUT/print.out
	for t in *.v3; do
		for opt in print-vst print-vst-extra; do
			run_v3c "" -$opt $t > $OUT/print.vst 2>&1
			echo "== $t -$opt" >> $OUT/print.out
			grep "implicit:" $OUT/print.vst >> $OUT/print.out
		done
	done
	diff expected.txt $OUT/print.out > $OUT/print.diff
	local code=$?
	check $code $OUT/print.diff
	if [ $code != 0 ]; then exit $code; fi
	cd ..
}

# Check the errors for ./inst/*.v3, which are only found when compiling the instantiations that a program uses
function do_inst_tests() {
	cd inst
	print_status Instantiation ""
	rm -f $OUT/inst.out
	for t in *.v3; do
		echo "== $t" >> $OUT/inst.out
		run_v3c "" -colors=false -target=x86-64-linux -output=$OUT $t > $OUT/inst.err 2>&1
		grep "Error" $OUT/inst.err >> $OUT/inst.out
	done
	diff expected.txt $OUT/inst.out > $OUT/inst.diff
	local code=$?
	check $code $OUT/inst.diff
	if [ $code != 0 ]; then exit $code; fi
	cd ..
}

if [ $# -gt 0 ]; then
	TESTS="$@"
else
	do_parser_tests
	do_seman_tests
	do_print_tests
	do_inst_tests

	TESTS=ann_*.v3
	execute_tests

	# The test runner for the JVM does not know AnnotationException.
	TEST_TARGETS=$(for t in $TEST_TARGETS; do if [[ $t != jvm && $t != jar ]]; then echo $t; fi; done)
	TESTS=exc_*.v3
fi

execute_tests
