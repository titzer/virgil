#!/bin/bash

. ../common.bash vmaddr

if [ $# -gt 0 ]; then
    TEST_LIST="$@"
else
    TEST_LIST=*.v3
fi


# All addresses must be 16KB-aligned (0x4000): arm64-linux uses 16KB pages, and an
# unaligned -vm-start-addr crashes the ELF writer (a checked cast overflows while
# computing segment offsets) since no real OS would ever load a segment at a
# non-page-aligned address in the first place.
#ADDRS_32="0x0000C000 0x000A0000 0x00300000 0x00910000 0x07000000 0x22220000 0x7FFF0000"
ADDRS_32="0x00300000 0x00910000 0x07000000 0x22220000 0x7FFF0000"
#ADDRS_48="0x100000000 0x200000000 0x333330000 0x4400044000 0x555500000000 0xFFFF12340000"
ADDRS_48="0x100000000 0x200000000 0x333330000 0x4400044000 0x555500000000"

# The heap is laid out at the end of the data segment, so a large heap pushes the
# highest address in the program image far past the 2GB and 4GB boundaries. The
# heap_*.v3 tests are run separately, once for each of these sizes; they scale
# themselves to the heap they are given. Large sizes only reserve virtual address
# space, since the tests touch just a few pages of it.
HEAP_SIZES_32=${HEAP_SIZES_32:="1m 1000m 1900m"}
# Wizard's JVM target caps a wasm memory at 30000 pages (1875MB), so stay below that.
HEAP_SIZES_WASM=${HEAP_SIZES_WASM:="1m 1000m 1800m"}
HEAP_SIZES_48=${HEAP_SIZES_48:="1m 3g 5g 12g 15000m"}
# Start addresses to combine with the heap sizes above.
HEAP_ADDRS_32=${HEAP_ADDRS_32:="0x00300000 0x7FFF0000"}
HEAP_ADDRS_48=${HEAP_ADDRS_48:="0x00300000 0x100000000"}

# Rosetta, which emulates x86-64 in docker on an arm64 host, touches every page of
# the heap as it loads a program, so there the heap has to fit in the memory of the
# docker VM, with some to spare. Prints the largest usable heap in megabytes, if limited.
function get_max_heap_mb() {
    local runners=$(cd $CONFIG && echo test-$target*)
    if [[ "$target" != x86-64-linux || "$runners" != "test-$target@docker" ]]; then
	return
    fi
    local info=$($CONFIG/docker info --format '{{.Architecture}} {{.MemTotal}}' 2> /dev/null)
    if [[ "$info" = aarch64* ]]; then
	echo $(( ${info#* } / 1048576 - 2048 ))
    fi
}

# Removes the heap sizes that are too large for the target from $HEAPS.
function limit_heap_sizes() {
    local max=$(get_max_heap_mb)
    if [ -z "$max" ]; then
	return
    fi
    local fit=""
    for heap in $HEAPS; do
	local mb=${heap%[mg]}
	if [[ "$heap" = *g ]]; then
	    mb=$(($mb * 1024))
	fi
	if [ "$mb" -le "$max" ]; then
	    fit="$fit $heap"
	else
	    print_status "  skipped" "$target -heap-size=$heap"
	    printf "${YELLOW}larger than the ${max}m usable in docker${NORM}\n"
	fi
    done
    HEAPS="$fit"
}

HEAP_TEST_LIST=$(ls $TEST_LIST | grep '^heap_')
ADDR_TEST_LIST=$(ls $TEST_LIST | grep -v '^heap_')

PREV_V3C_OPTS="$V3C_OPTS"

# Vary the start address of the program image, with the default (small) heap.
for target in $TEST_TARGETS; do
    case "$(get_vm_addr_width $target)" in
	"32")
	    ADDRS="$ADDRS_32"
	    TESTS=$(echo $ADDR_TEST_LIST | tr ' ' '\n' | grep -v _64.v3)
	    ;;
	"48")
	    ADDRS="$ADDRS_32 $ADDRS_48"
	    if [ "$target" = arm64-darwin ]; then
		# macOS on Apple Silicon reserves [0x180000000, 0x300000000) for the dyld shared
		# region and [0x1000000000, 0x7000000000) for the GPU; images cannot be placed there.
		ADDRS="$ADDRS_32 0x100000000 0x300000000 0x333330000 0x8800088000 0x555500000000"
	    fi
	    TESTS="$ADDR_TEST_LIST"
	    ;;
	*)
	    continue
	    ;;
    esac

    if [ -z "$TESTS" ]; then continue; fi

    for addr in $ADDRS; do
	V3C_OPTS="$PREV_V3C_OPTS -vm-start-addr=$addr"
	compile_target_tests $target || exit $?
	execute_target_tests $target || exit $?
    done
done

# Vary the heap size, at a couple of different start addresses.
for target in $TEST_TARGETS; do
    case "$(get_vm_addr_width $target)" in
	"32")
	    if [ "$target" = wasm ]; then
		HEAPS="$HEAP_SIZES_WASM"
	    else
		HEAPS="$HEAP_SIZES_32"
	    fi
	    ADDRS="$HEAP_ADDRS_32"
	    TESTS=$(echo $HEAP_TEST_LIST | tr ' ' '\n' | grep -v _64.v3)
	    ;;
	"48")
	    HEAPS="$HEAP_SIZES_48"
	    ADDRS="$HEAP_ADDRS_48"
	    if [ "$target" = arm64-darwin ]; then
		# start above the reserved ranges, so that even the largest heap fits below the next one
		ADDRS="0x300000000 0x7000000000"
	    fi
	    TESTS="$HEAP_TEST_LIST"
	    ;;
	*)
	    continue
	    ;;
    esac

    if [ -z "$TESTS" ]; then continue; fi

    limit_heap_sizes

    for addr in $ADDRS; do
	for heap in $HEAPS; do
	    V3C_OPTS="$PREV_V3C_OPTS -vm-start-addr=$addr -heap-size=$heap"
	    compile_target_tests $target || exit $?
	    execute_target_tests $target || exit $?
	done
    done
done
