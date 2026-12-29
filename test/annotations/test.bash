#!/usr/bin/env bash

. ../common.bash annotations

V3C_OPTS="$V3C_OPTS -lang:annotations -lang:open-types -lang:descriptors -lang:read-only-arrays"

if [ $# -gt 0 ]; then
	TESTS="$@"
else
	do_parser_tests
	do_seman_tests

	TESTS=*.v3
fi

execute_tests
