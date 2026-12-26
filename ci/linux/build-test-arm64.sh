#!/usr/bin/env bash
# Builds and tests the arm64-linux target on a native arm64 linux host, such as
# GitHub's ubuntu-24.04-arm runners. The stable compiler has no arm64-linux
# binary and does not know the target, so by default the compiler under test is
# hosted on the JVM (TEST_HOST=jar): stable compiles the bootstrap compiler to a
# JAR, the suites run on that, and the bootstrap check recompiles it to a JAR as
# well. With TEST_HOST=arm64-linux, a JAR compiled by stable takes the place of
# the stable compiler, and the compilers under test are native binaries.
# Set AENEAS_TEST to "bootstrap" or "current" to test only one of the two.

SOURCE="${BASH_SOURCE[0]}"
DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"

VIRGIL_LOC="${DIR}/../.."
TEST_DIR="${VIRGIL_LOC}/test"

if [ "$(uname -sm)" != "Linux aarch64" ]; then
    echo "This test requires an arm64 linux host."
    exit 1
fi

if [ "$(type -t java)" = "" ]; then
    echo "Install java"
    sudo apt -y install default-jre-headless
fi

if [ "$(type -t nasm)" = "" ]; then
    echo "Install nasm"
    sudo apt -y install nasm
fi

"${TEST_DIR}"/configure

export TEST_HOST=${TEST_HOST:=jar}
if [ "$TEST_HOST" != jar ]; then
    JAR=/tmp/$USER/virgil-arm64/jar
    mkdir -p $JAR
    echo "Compiling (stable -> $JAR/Aeneas)..."
    (cd "$VIRGIL_LOC" && V3C=bin/stable/jar/Aeneas bin/v3c-jar -output=$JAR aeneas/src/*/*.v3 $(cat aeneas/DEPS)) || exit $?
    export V3C_STABLE=$JAR/Aeneas
fi

V3C_OPTS="$@" PROGRESS_ARGS=c TEST_TARGETS="v3i arm64-linux" "${TEST_DIR}"/all.bash || exit $?

# The arm64 assembler tests need a native arm64 "as" and "objdump", so they are
# not among the default suites. Run them on a compiler that all.bash just built
# and tested.
TESTED=/tmp/$USER/virgil-test${CI_DIR:+/$CI_DIR}/aeneas/${AENEAS_TEST:-bootstrap}/$TEST_HOST/Aeneas
echo --------------------------------------------------------------------------------
echo "($TESTED) asm/arm64"
(cd "${TEST_DIR}/asm/arm64" && AENEAS_TEST=$TESTED PROGRESS_ARGS=c ./test.bash) || exit $?
