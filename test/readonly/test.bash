#!/usr/bin/env bash

. ../common.bash readonly

V3C_OPTS="$V3C_OPTS -lang:read-only-arrays"

if [ $# -gt 0 ]; then
	TESTS="$@"
else
	do_parser_tests
	do_seman_tests
	# conversions that are allowed only with covariant arrays
	(cd covariant; V3C_OPTS="$V3C_OPTS -lang:covariant-arrays"; do_seman_tests) || exit $?

	TESTS=*.v3
fi

execute_tests
