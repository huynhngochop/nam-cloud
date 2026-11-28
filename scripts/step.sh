#!/usr/bin/env bash
# Run a command; on failure publish its last lines as a GitHub annotation
# (annotations are visible on the commit even where raw logs are not)
# and exit with the command's own non-zero code.
# Usage: scripts/step.sh "Title" cmd args...
title="$1"; shift
log="$(mktemp)"
"$@" >"$log" 2>&1
code=$?
cat "$log"
if [ "$code" -ne 0 ]; then
  msg="$(tail -n 25 "$log" | sed -e 's/%/%25/g' | sed -e ':a;N;$!ba;s/\n/%0A/g')"
  echo "::error title=${title}::${msg}"
fi
exit "$code"
