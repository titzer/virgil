#!/usr/bin/env bash

. ../common.bash annotations

V3C_OPTS="$V3C_OPTS -lang:annotations -lang:open-types -lang:descriptors -lang:read-only-arrays"

# Check the implicit annotations that -print-vst and -print-vst-extra show for ./print/*.v3
function do_print_tests() {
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

if [ $# -gt 0 ]; then
	TESTS="$@"
else
	do_parser_tests
	do_seman_tests
	do_print_tests

	TESTS=*.v3
fi

execute_tests
