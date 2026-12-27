#!/usr/bin/env bash

TMP_DIR=${TMPDIR:-/tmp}
for f in core cast variants range large; do
    v3c $V3C_OPTS -test -test.gc=${TMP_DIR%/}/$f.gc ../$f/*.v3
    sort ${TMP_DIR%/}/$f.gc > $f.gc
done
