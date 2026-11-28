#!/usr/bin/env bash
# Run a command; on failure publish its last lines as a GitHub annotation
# (annotations are visible on the commit even where raw logs are not).
# Usage: scripts/step.sh "Title" cmd args...
title="$1"; shift
log="$(mktemp)"
if "$@" >"$log" 2>&1; then cat "$log"; exit 0; fi
code=$?
cat "$log"
msg="$(tail -n 25 "$log" | sed -e 's/%/%25/g' | sed -e ':a;N;$!ba;s/\n/%0A/g')"
echo "::error title=${title}::${msg}"
exit "$code"
