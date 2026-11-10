#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
support=$(mktemp -d "${TMPDIR:-/tmp}/quill-test.XXXXXX")
domain="app.quill.test.$$"
trap 'rm -rf "$support"; defaults delete "$domain" >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$domain.plist"' EXIT
QUILL_DEFAULTS="$domain" QUILL_SUPPORT="$support" swift test "$@"
