#!/usr/bin/env bash
set -euo pipefail

: "${TASK:=build}"

./gradlew "$TASK" --no-daemon --console=plain \
  -Dorg.gradle.jvmargs="-Xmx2g -Dfile.encoding=UTF-8" \
  -Dorg.gradle.worker.jvmargs="-Xmx2g"
