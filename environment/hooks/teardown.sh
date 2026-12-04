#!/bin/bash
set -euo pipefail
W=/app
# restore the pristine header so edits to it can't be graded
cp /app/data/task/include/kv_api.h "$W/include/kv_api.h"
# pack what the model produced; ANSWER is a placeholder until the box names the path
if [ -n "${ANSWER:-}" ]; then
  tar -C "$W" -cf "$ANSWER" src
fi