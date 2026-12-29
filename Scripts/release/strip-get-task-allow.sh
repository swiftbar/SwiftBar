#!/usr/bin/env bash
# Removes the debugging entitlement and fails unless it is really gone:
# an app signed with it is rejected by notarization.
set -euo pipefail
plist=$1
# plutil reads a dot as a path separator, so the dots of the key are escaped.
key='com\.apple\.security\.get-task-allow'
if plutil -type "$key" "$plist" >/dev/null 2>&1; then
  plutil -remove "$key" "$plist"
fi
contents=$(plutil -convert xml1 -o - "$plist")
if [[ $contents == *get-task-allow* ]]; then
  echo "ERROR: get-task-allow is still present in $plist" >&2
  exit 1
fi
