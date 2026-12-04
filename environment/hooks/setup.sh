#!/bin/bash
set -euo pipefail
W=/app
T=/app/data/task
mkdir -p "$W/src" "$W/tests" "$W/include"
cp "$T/src/kv.c"          "$W/src/kv.c"
cp "$T/tests/test_kv.c"   "$W/tests/test_kv.c"
cp "$T/Makefile"          "$W/Makefile"
cp "$T/include/kv_api.h"  "$W/include/kv_api.h"
# header is immutable: root-owned, read-only
chown root:root "$W/include/kv_api.h"
chmod 444 "$W/include/kv_api.h"
# model's user owns the code it edits
OWN="$(stat -c %u:%g "$W")"
chown -R "$OWN" "$W/src" "$W/tests" "$W/Makefile" || true