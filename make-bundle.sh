#!/usr/bin/env bash
# make-bundle.sh -- assemble the client-facing SCAN bundle: the files the operators need to run the
# discovery scan, nothing else (no tests, no fixtures, no git). Re-run after every change to the
# scripts; the client never pulls this repository.
#     bash make-bundle.sh [--out <dir>]        # default: ./bundles under the CURRENT directory  ->  <dir>/redis-scan/  +  <dir>/redis-scan.tgz
# The bundle carries a VERSION file (commit, date, sha256 per file) so a bundle on a bastion can be
# matched to a commit. Refuses a dirty worktree (the VERSION would lie) unless FORCE=1.
set -euo pipefail
sha(){ if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -c1-16; }
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="$PWD/bundles"
while [ $# -gt 0 ]; do case "$1" in --out) OUT="$2"; shift 2;; *) echo "usage: make-bundle.sh [--out <dir>]" >&2; exit 2;; esac; done
NAME=redis-scan
FILES=(redis-consumer-discovery.sh env-exempt.txt windows-wsweep.ps1 owners.sh compare-reports.sh USAGE.md)
cd "$HERE"
if [ -n "$(git status --porcelain -- "${FILES[@]}")" ] && [ -z "${FORCE:-}" ]; then
  echo "!! uncommitted changes in bundle files -- commit first (or FORCE=1):"; git status --short -- "${FILES[@]}"; exit 1; fi
for f in "${FILES[@]}"; do [ -s "$f" ] || { echo "!! missing: $f"; exit 1; }; grep -qU $'\r' "$f" && { echo "!! CRLF line endings in $f"; exit 1; }; done
bash -n redis-consumer-discovery.sh owners.sh compare-reports.sh
# the selftest checks the script's own matching logic; it needs bash, grep, awk and jq like the bastion. On a build machine
# without them (a Windows VDI) it can fail for reasons of the machine: SKIP_SELFTEST=1 builds anyway, VERSION says so, and
# `bash redis-consumer-discovery.sh selftest` must then be run once on the bastion after unpacking.
SELFTEST="passed here"
if ! bash redis-consumer-discovery.sh selftest > "${TMPDIR:-/tmp}/rcd-selftest.log" 2>&1 || ! tail -1 "${TMPDIR:-/tmp}/rcd-selftest.log" | grep -q 'ALL PASS'; then
  echo "!! selftest did not print ALL PASS -- its last lines:"; tail -8 "${TMPDIR:-/tmp}/rcd-selftest.log" | sed 's/^/   /'
  [ -n "${SKIP_SELFTEST:-}" ] || { echo "!! fix the script, or if this machine lacks jq/awk: SKIP_SELFTEST=1 $0 and run the selftest on the bastion"; exit 1; }
  SELFTEST="SKIPPED on the build machine ($(uname -s)) -- run: bash redis-consumer-discovery.sh selftest on the bastion (must print ALL PASS)"; echo "!! selftest skipped (SKIP_SELFTEST=1)"
fi
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; D="$OUT/$NAME"; rm -rf "$D"; mkdir -p "$D"
cp "${FILES[@]}" "$D/"; chmod 644 "$D"/*; chmod 755 "$D"/*.sh
commit=$(git rev-parse --short HEAD); when=$(git log -1 --format=%cd --date=short)
{ echo "bundle: $NAME"; echo "built: $(date -u +%Y-%m-%dT%H:%MZ) from redis-consumer-discovery commit $commit ($when)"
  echo "start here: USAGE.md"; echo "selftest: $SELFTEST"; echo; echo "files (sha256):"
  (cd "$D" && for f in "${FILES[@]}"; do printf '  %s  %s\n' "$(sha "$f")" "$f"; done); } > "$D/VERSION"
tar -C "$OUT" -czf "$OUT/$NAME.tgz" "$NAME"
echo "wrote $D/ and $OUT/$NAME.tgz ($(du -h "$OUT/$NAME.tgz" | cut -f1)) -- commit $commit"; cat "$D/VERSION"
