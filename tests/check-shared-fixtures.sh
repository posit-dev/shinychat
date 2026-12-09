#!/usr/bin/env bash
# Fail when the R copies of the shared history fixtures drift from the
# canonical files in tests/shared/.
#
# Usage: tests/check-shared-fixtures.sh [SHARED_DIR [R_FIXTURE_DIR]]
#
# Every tests/shared/*.json must have a byte-identical copy in the R fixture
# directory, and every R-side history-*.json must have a shared source. The
# check only reads files; `make r-sync-fixtures` is the one place that writes
# the copies, so the remedy for any failure below is: run it and commit.
set -u

root="$(cd "$(dirname "$0")/.." && pwd)"
shared="${1:-$root/tests/shared}"
r_fixtures="${2:-$root/pkg-r/tests/testthat/fixtures}"

status=0

for src in "$shared"/*.json; do
  name="$(basename "$src")"
  copy="$r_fixtures/$name"
  if [ ! -f "$copy" ]; then
    echo "MISSING: $copy (no R copy of tests/shared/$name)" >&2
    status=1
  elif ! cmp -s "$src" "$copy"; then
    echo "DRIFT:   $copy differs from tests/shared/$name" >&2
    status=1
  fi
done

for copy in "$r_fixtures"/history-*.json; do
  [ -e "$copy" ] || continue
  name="$(basename "$copy")"
  if [ ! -f "$shared/$name" ]; then
    echo "ORPHAN:  $copy has no source in tests/shared/" >&2
    status=1
  fi
done

if [ "$status" -ne 0 ]; then
  cat >&2 <<'MSG'

Shared history fixtures are out of sync with pkg-r/tests/testthat/fixtures/.
Edit fixtures only under tests/shared/, then run:

    make r-sync-fixtures

and commit the result. (For an ORPHAN, delete the stale R copy instead.)
MSG
  exit "$status"
fi

echo "Shared history fixtures are in sync with pkg-r."
