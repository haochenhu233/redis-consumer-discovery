#!/usr/bin/env bash
# redis-consumer-discovery.sh  (single-file tool)
#
# Discover which CF apps consume each Blacksmith-managed redis, and HOW
# (cf-bind / static-ref / unknown / external), for the redis->valkey migration.
# Traces from the redis side -> diego cell -> app, so it also finds consumers
# that have NO cf binding / env / manifest (invisible to config scans).
#
# READ-ONLY everywhere: ss without -K, cf curl GETs, cfdot reads. Run from the
# bastion. The SAME file also runs as the on-host worker (scp'd to redis VM/cell).
#
# Usage:
#   redis-consumer-discovery.sh <subcommand> <env> [output-dir] [flags]
#
#   <env>         genesis env name; a trailing ".yml" is stripped.
#   [output-dir]  where intermediate/output files go; default = current dir.
#
# genesis access model (do NOT hardcode deployment names; note the leading @):
#   genesis @<env>    b <args>   == bosh -e <env>             <args>   (director level; redis via -d)
#   genesis @<env>:cf b <args>   == bosh -e <env> -d <env>-cf <args>   (CF / diego cells)
#
# Subcommands:
#   preflight <env> [out] [--redis <dep>] [--cell <group/idx>]
#   inventory | census --redis <dep> | sweep --cell <inst> | resolve | classify | report   (built stepwise)
set -uo pipefail

# ---- arg parse ----
# orchestrator (on bastion):  <subcommand> <env> [output-dir] [--redis d] [--cell i]
# worker (scp'd to a host, no <env>):  _worker-census | _worker-sweep
SUB="${1:-}"; shift || true
[ -z "$SUB" ] && { echo "usage: $(basename "$0") <subcommand> <env> [--path <dir>] [--redis <dep>] [--cell <group/idx>] [scan-apps: --only-static | --retry-errors]"; exit 1; }
ENV=""; OUT="."; REDIS_DEP=""; CELL_INSTANCE="diego-cell/0"; SELF=""; PATH_BASE=""; ONLY_STATIC=""; RETRY_ERRORS=""
# Directory layout under the BASE path (--path, or a positional dir, else the current dir):
#   <base>/backward/   -- run / reclassify / census / sweep / resolve / classify / report / ...
#   <base>/forward/    -- scan-apps / list-redis / ghosts
#   <base>/merged_report.csv  -- merge (works at the base level; reads backward/ + forward/)
case "$SUB" in
  _worker-*|selftest) : ;;                          # workers run on-host; selftest needs no env
  *)
    ENV="${1:-}"; shift || true
    [ -z "$ENV" ] && { echo "ERROR: <env> is required"; exit 1; }
    ENV="${ENV#@}"; ENV="${ENV%.yml}"               # normalize: strip leading @ and trailing .yml
    if [ "${1:-}" ] && [ "${1:0:1}" != "-" ]; then PATH_BASE="$1"; shift; fi   # optional positional base
    while [ "${1:-}" ]; do
      case "$1" in
        --path)  PATH_BASE="${2:-}"; shift 2 ;;
        --redis) REDIS_DEP="${2:-}"; shift 2 ;;
        --cell)  CELL_INSTANCE="${2:-}"; shift 2 ;;
        --only-static) ONLY_STATIC=1; shift ;;      # scan-apps: redo step 3 for the apps already in fwd_static.tsv only
        --retry-errors) RETRY_ERRORS=1; shift ;;    # scan-apps: redo step 3 for the apps whose env/manifest read failed
        *) echo "ERROR: unknown arg '$1'"; exit 1 ;;
      esac
    done
    [ -n "$ONLY_STATIC" ] && [ "$SUB" != scan-apps ] && { echo "ERROR: --only-static is a scan-apps option (got: $SUB)"; exit 1; }
    [ -n "$RETRY_ERRORS" ] && [ "$SUB" != scan-apps ] && { echo "ERROR: --retry-errors is a scan-apps option (got: $SUB)"; exit 1; }
    [ -n "$RETRY_ERRORS" ] && [ -n "$ONLY_STATIC" ] && { echo "ERROR: --retry-errors and --only-static are two different re-runs of step 3; one at a time"; exit 1; }
    PATH_BASE="${PATH_BASE:-.}"
    mkdir -p "$PATH_BASE" 2>/dev/null || { echo "ERROR: cannot create path '$PATH_BASE'"; exit 1; }
    case "$SUB" in
      scan-apps|list-redis|ghosts|scan-ups) OUT="$PATH_BASE/forward" ;;    # forward scan artifacts
      merge)                       OUT="$PATH_BASE" ;;            # base: reads backward/ + forward/
      *)                           OUT="$PATH_BASE/backward" ;;   # backward scan artifacts
    esac
    mkdir -p "$OUT"
    SELF="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")"
    ;;
esac

# ---- env-exempt: variable names that count for NOTHING in the static-ref checks (2026-11-30) ----
# The client has apps with REDIS_CACHE_TTL / REDIS_CACHE_ENABLED / REDIS_CACHETIME_IN_MIN / REDIS_PORT -- names
# that say "redis" but neither select a binding nor hold an address; they made every such app a hazard
# (env-key, or env-var through the PORT suffix of the host pattern). env-exempt.txt next to this script
# (override: RCD_ENV_EXEMPT=<file>): one name per line, '#' comments, CR-tolerant (written on Windows),
# case-insensitive, an exact name or PREFIX*. Loaded once. _exempt_env / _exempt_man strip those variables
# from the env JSON / the manifest text BEFORE any check (scan-apps step 3 and the backward classify both
# call them -- one normalisation, two consumers), and merge strips them from the key: targets of an older
# fwd_static.tsv. An exempt variable then counts as neither a name nor a value -- where it is a VARIABLE; the
# name written elsewhere in a manifest (command: node app.js --port $REDIS_PORT) still matches the host pattern
# and is reported, on purpose: that is a reference the scan cannot judge. No file = nothing exempt, said once
# per command, never silently. The list is loaded for EVERY subcommand (fail-fast: a bad line stops a BOSH-side
# step too, rather than a later merge quietly running without the list).
EXEMPT_JSON='[]'; EXEMPT_N=0; EXEMPT_FILE=""; EXEMPT_DEFAULT=""
load_exempt(){
  [ -n "$SELF" ] || return 0
  EXEMPT_DEFAULT="$(dirname "$SELF")/env-exempt.txt"
  local f="${RCD_ENV_EXEMPT:-$EXEMPT_DEFAULT}" names bad
  [ "$f" = none ] && { EXEMPT_DEFAULT="(RCD_ENV_EXEMPT=none)"; return 0; }   # explicit off, whatever file is beside the script
  [ -n "${RCD_ENV_EXEMPT:-}" ] && [ ! -s "$f" ] && { echo "ERROR: RCD_ENV_EXEMPT=$f: no such file or empty (use RCD_ENV_EXEMPT=none to exempt nothing)" >&2; exit 1; }
  [ -s "$f" ] || return 0
  names=$(tr -d '\r' < "$f" | sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//')
  bad=$(printf '%s\n' "$names" | grep -n . | grep -vE '^[0-9]+:[A-Za-z0-9_.-]+\*?$' | head -3 | paste -sd' ' -)
  [ -z "$bad" ] || { echo "ERROR: $f: one variable name per line (letters, digits, _ . -; a trailing * for a prefix) -- bad (line:text): $bad" >&2; exit 1; }
  EXEMPT_JSON=$(printf '%s\n' "$names" | grep . | tr 'A-Z' 'a-z' | LC_ALL=C sort -u | jq -R . | jq -sc .)
  EXEMPT_N=$(printf '%s' "$EXEMPT_JSON" | jq 'length')
  if [ "$EXEMPT_N" = 0 ]; then EXEMPT_DEFAULT="$f"; else EXEMPT_FILE="$f"; fi   # comments-only file: "no names", named
}
load_exempt
# jq: is this (lower-cased) name exempt? exact match, or PREFIX* -> startswith
EXEMPT_JQ='def exempt: ascii_downcase as $k | any($ex[]; . as $p | if endswith("*") then ($k|startswith($p[:-1])) else $k==$p end);'
# exempt_note <command>: say once what is exempt (or that nothing is) and leave the list next to the artifacts
exempt_note(){
  if [ "$EXEMPT_N" = 0 ]; then echo "$1: env-exempt: no list ($EXEMPT_DEFAULT absent or has no names) -- every variable named after redis counts"; rm -f "$OUT/env-exempt.applied"
  else echo "$1: env-exempt: $EXEMPT_N name(s) from $EXEMPT_FILE count for nothing: $(printf '%s' "$EXEMPT_JSON" | jq -r 'join(";")')"
    printf '%s' "$EXEMPT_JSON" | jq -r '.[]' > "$OUT/env-exempt.applied"; fi
}
# _exempt_env <env JSON>: the same JSON without the exempt variables (compact). Non-JSON passes through untouched.
_exempt_env(){ if [ "$EXEMPT_N" = 0 ]; then printf '%s' "$1"; return; fi
  printf '%s' "$1" | jq -c --argjson ex "$EXEMPT_JSON" "$EXEMPT_JQ"' if type=="object" and (.var|type)=="object" then .var |= with_entries(select(.key|exempt|not)) else . end' 2>/dev/null || printf '%s' "$1"; }
# _exempt_man <manifest YAML>: the same text without the lines whose key (`  NAME: value`) is exempt
_exempt_man(){ if [ "$EXEMPT_N" = 0 ] || [ -z "$1" ]; then printf '%s' "$1"; return; fi
  # A dropped key takes its continuation lines with it (Psych folds a long plain scalar onto deeper-indented lines:
  # the value must not survive as a `manifest` hit). Quoted keys ("REDIS_PORT": x) are matched too. No POSIX
  # bracket classes: the bastion's awk may be mawk 1.3.3 (review 2026-11-30, 3/4/6).
  printf '%s\n' "$1" | awk -v ex="$(printf '%s' "$EXEMPT_JSON" | jq -r 'join(";")')" '
    BEGIN { n=split(ex, a, ";"); for (i=1;i<=n;i++) { if (a[i] ~ /\*$/) pre[substr(a[i],1,length(a[i])-1)]=1; else ex_[a[i]]=1 }; drop=-1 }
    { k=$0; sub(/^[ \t]*/, "", k); ind=length($0)-length(k)
      if (drop>=0) { if (k!="" && ind>drop) next; drop=-1 }          # inside a dropped key: deeper lines go too
      sub(/^["\047]/, "", k)
      if (k ~ /^[A-Za-z0-9_.-]+["\047]?[ \t]*:/) { sub(/["\047]?[ \t]*:.*/, "", k); kl=tolower(k); hit=(kl in ex_)
        if (!hit) for (p in pre) if (index(kl, p)==1) hit=1
        if (hit) { drop=ind; next } }
      print }'; }
# _exempt_keys <a;b;c>: the names that are not exempt, ;-joined (merge, on an older fwd_static.tsv)
_exempt_keys(){ if [ "$EXEMPT_N" = 0 ]; then printf '%s' "$1"; return; fi
  printf '%s' "$1" | tr ';' '\n' | grep . | jq -R . | jq -r --argjson ex "$EXEMPT_JSON" "$EXEMPT_JQ"' select(exempt|not)' | paste -sd';' -; }

# ---- genesis helpers ----
# Optional hang-protection: only wrap genesis in `timeout` when RCD_SSH_TIMEOUT is explicitly
# set AND a GNU-style timeout exists. Default = direct call (some bastions have BusyBox timeout
# that needs `-t`, or genesis misbehaves off a TTY -- either breaks discovery). Opt in with e.g.
# RCD_SSH_TIMEOUT=120 once you've confirmed `timeout 1 true` works on your bastion.
_gt(){
  if [ -n "${RCD_SSH_TIMEOUT:-}" ] && command -v timeout >/dev/null 2>&1 && timeout 1 true 2>/dev/null; then
    timeout "$RCD_SSH_TIMEOUT" "$@"
  else
    "$@"
  fi
}
g_dir(){ _gt genesis "@$ENV"    b "$@"; }           # genesis @<env> b ...     (director; add -d for redis)
g_cf(){  _gt genesis "@$ENV:cf" b "$@"; }           # genesis @<env>:cf b ...  (CF / diego cells)
line(){ printf '\n=== %s ===\n' "$1"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
# cfdot is provisioned via the diego LOGIN profile (adds it to PATH + exports BBS certs/env).
# A non-interactive `sudo cfdot` runs with secure_path and no profile -> "command not found".
# So cfdot always runs through the scp'd worker via a login shell (bash -lc). Override the
# command with CFDOT=... if a foundation names it differently.
CFDOT="${CFDOT:-cfdot}"
# group/uuid instance slug of a deployment (ignores the 'Using ... https://' banner)
dep_slug(){ g_dir -d "$1" instances 2>/dev/null \
  | grep -oE '[a-z][a-z0-9_-]*/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1; }
# cell instance slug (group/uuid) for a given cell IP, from the CF deployment vms
# ip_re <ip>: an ERE that matches the IP as a WHOLE address only -- not as a prefix/suffix of a
# longer one (10.237.1.8 must NOT match 10.237.1.84 or 110.237.1.8). Works for plain
# "10.1.2.3:6379" and ss's v4-mapped form "[::ffff:10.1.2.3]:6379". Every place that
# searches text for an IP MUST use this instead of grep -F (field bug: phantom rows).
ip_re(){ printf '(^|[^0-9.])%s([^0-9.]|$)' "${1//./\\.}"; }

# selftest: regression tests for text-matching helpers. No env needed:
#     bash redis-consumer-discovery.sh selftest
# Exists because of a field bug (2026-09-21): IPs matched as substrings -> phantom rows.
cmd_selftest(){
  local fail=0
  t(){ # t <desc> <expected-line-count> <ip> <<< lines
    local desc="$1" want="$2" ip="$3" got; got=$(grep -cE "$(ip_re "$ip")" || true)
    if [ "$got" = "$want" ]; then echo "PASS  $desc"; else echo "FAIL  $desc (want $want, got $got)"; fail=1; fi; }
  local ss=$'0 0 10.255.4.9:47632 10.237.1.84:6379\n0 0 10.255.4.9:47633 10.237.1.8:6379\n0 0 [::ffff:10.255.4.10]:5001 [::ffff:10.237.1.84]:6379\n0 0 10.255.4.9:5002 110.237.1.8:6379\n0 0 10.255.4.9:5003 10.237.1.80:6379'
  t "ss: 10.237.1.8 matches only its own connection (not .84/.80/110.x)" 1 10.237.1.8   <<< "$ss"
  t "ss: 10.237.1.84 matches plain + v4-mapped forms"                    2 10.237.1.84  <<< "$ss"
  t "ss: 10.237.1.80 matches only itself"                                1 10.237.1.80  <<< "$ss"
  t "ss: unknown IP matches nothing"                                     0 10.237.1.9   <<< "$ss"
  local vms=$'diego-cell/aaaa running z1 10.237.2.50\ndiego-cell/bbbb running z1 10.237.2.5\ndiego-cell/cccc running z1 210.237.2.5'
  t "bosh vms: peer 10.237.2.5 resolves to exactly one cell"             1 10.237.2.5   <<< "$vms"
  t "env json: 10.237.1.84 in env is NOT a ref to 10.237.1.8"            0 10.237.1.8   <<< '{"var":{"REDIS_HOST":"10.237.1.84"}}'
  t "env json: 10.237.1.8 in env IS a ref to 10.237.1.8"                 1 10.237.1.8   <<< '{"var":{"REDIS_HOST":"10.237.1.8"}}'
  t "url form: redis://10.237.1.8:6379 is a ref to 10.237.1.8"           1 10.237.1.8   <<< 'redis://10.237.1.8:6379/0'
  # api_err: an error document / junk / empty must NEVER look like a good (empty) response
  ae(){ local desc="$1" want="$2" got; got=$(api_err "$3"); if { [ "$want" = none ] && [ -z "$got" ]; } || { [ "$want" = some ] && [ -n "$got" ]; }; then echo "PASS  $desc"; else echo "FAIL  $desc (got: $got)"; fail=1; fi; }
  ae "api_err: good list response -> no error"            none '{"pagination":{"total_results":0},"resources":[]}'
  ae "api_err: good object response -> no error"          none '{"var":{"A":"b"}}'
  ae "api_err: CF error document -> error text"           some '{"errors":[{"title":"CF-BadQueryParameter","detail":"The query parameter is invalid: Unknown query parameter(s)"}]}'
  ae "api_err: not-authorized document -> error text"     some '{"errors":[{"title":"CF-NotAuthorized","detail":"You are not authorized to perform the requested action"}]}'
  ae "api_err: empty response -> error text"              some ''
  ae "api_err: non-JSON (HTML error page) -> error text"  some '<html>502 Bad Gateway</html>'
  # resume check: deployment name must match as a whole field
  local conns=$'np\tredis-cache-small-aaaa\t10.1.1.1\t6379\t10.2.2.2\t5\nnp\tredis-cache-small-aaaa-bbbb\t10.1.1.2\t6379\t10.2.2.3\t6'
  if grep -qF -- $'\t'"redis-cache-small-aaaa"$'\t' <<< "$conns" && ! grep -qF -- $'\t'"redis-cache-small-aaa"$'\t' <<< "$conns"; then
    echo "PASS  resume: deployment name matched as a whole field"; else echo "FAIL  resume: deployment name field match"; fail=1; fi
  [ "$fail" = 0 ] && echo "selftest: ALL PASS" || { echo "selftest: FAILURES"; exit 1; }
}

cell_slug_for_ip(){ g_cf vms 2>/dev/null | grep -E "$(ip_re "$1")" \
  | grep -oE '[a-z][a-z0-9_-]*/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1; }

# cf_paginate <v3-path>: emit .resources[] (compact JSON, one per line) across ALL pages of a v3
# list endpoint, following pagination.next. Used by the forward scan (scan-apps). Uses the current
# `cf` session -- no genesis/bosh.
# api_err <json>: the CF API's own error text if the response is an error document, not JSON, or
# empty; prints NOTHING for a good response. RULE: every cf curl result goes through this (or a
# shape check) before it is used -- an error must never be read as "empty list" / "0" / "no match".
api_err(){ local j="$1"
  [ -z "$j" ] && { echo "empty response (timeout / not logged in?)"; return; }
  printf '%s' "$j" | jq -e . >/dev/null 2>&1 || { echo "non-JSON response"; return; }
  printf '%s' "$j" | jq -r 'if type=="object" and has("errors") then [.errors[] | "\(.title // "error"): \(.detail // "")"] | join("; ") else empty end' 2>/dev/null; }
# cf_raw <path> <tmpfile>: one GET whose body is written by the CLI itself to <tmpfile> (--output) and printed from there;
#   nothing of the body goes through the CLI's stdout templating. An empty/absent file = empty response (timeout, panic).
cf_raw(){ rm -f "$2"; timeout 20 cf curl "$1" --output "$2" >/dev/null 2>&1; [ -s "$2" ] && cat "$2"; }
# man_err <body>: like api_err, for /v3/apps/:guid/manifest ONLY -- that endpoint answers YAML on success
# (api_err would score every manifest "non-JSON response": 2026-10-24, every manifest of a 5.5k-app scan).
# Errors still come back as JSON (404/403), so: empty -> error; JSON -> its errors, or "not a manifest";
# anything else must carry an 'applications:' block.
man_err(){ local b="$1"
  [ -z "$b" ] && { echo "empty response (timeout / not logged in?)"; return; }
  if printf '%s' "$b" | jq -e . >/dev/null 2>&1; then local e; e=$(api_err "$b"); echo "${e:-unexpected JSON body (a manifest is YAML)}"; return; fi
  printf '%s\n' "$b" | grep -q '^applications:' || echo "unexpected manifest body (no applications: block)"; }
# api_fail <what> <error>: report loudly AND record in $OUT/.api_errors. Needed because most calls
# run inside pipelines / background workers, where exit cannot stop the parent; the command checks
# the marker file and fails at the end.
api_fail(){ echo "!! CF API ERROR: $1 -- $2" >&2; printf '%s\t%s\n' "$1" "$2" >> "${OUT:-.}/.api_errors"; }
api_errors_check(){ # <command-name>: fail if any API error was recorded
  [ -s "${OUT:-.}/.api_errors" ] || return 0
  echo "!! $1: $(wc -l < "$OUT/.api_errors" | tr -d ' ') CF API error(s) -- results are INCOMPLETE. First few:" >&2
  head -5 "$OUT/.api_errors" | sed 's/^/     /' >&2
  return 1; }

cf_paginate(){
  local next="$1"
  while [ -n "$next" ] && [ "$next" != "null" ]; do
    local page e; page=$(timeout 60 cf curl "$next" 2>/dev/null)
    e=$(api_err "$page"); [ -n "$e" ] && { api_fail "$next" "$e"; return 1; }
    printf '%s' "$page" | jq -e 'type=="object" and has("resources")' >/dev/null 2>&1 || { api_fail "$next" "response has no .resources"; return 1; }
    printf '%s' "$page" | jq -c '.resources[]'
    next=$(printf '%s' "$page" | jq -r '.pagination.next.href // "null"' 2>/dev/null)
    [ "$next" != "null" ] && [ -n "$next" ] && next="/v3/${next#*/v3/}"   # strip host -> path for cf curl
  done
  return 0     # the test above is false on the last page; without this a successful listing exits 1
}

# ---------------------------------------------------------------- preflight ---
# NOTE: remote commands run via `... ssh <inst> -c '<cmd>'` MUST avoid double-quotes
# and parentheses -- they do not survive the genesis->bosh->ssh layering (the remote
# shell sees a bare '('). Keep remote commands to simple tokens, pipes, ; and redirects.
cmd_preflight(){
  echo "env=$ENV  output=$OUT"

  line "0.a  discover redis deployments  (pick one -> --redis)"
  g_dir deployments 2>/dev/null | grep -iE 'redis|valkey' | head

  line "0.b  discover the diego-cell instance group name"
  g_cf vms 2>/dev/null | grep -iE 'diego|cell|compute' | head

  if [ -z "$REDIS_DEP" ]; then
    echo; echo ">> re-run with:  preflight $ENV --redis <redis-dep>   for the primitive checks"; return 0
  fi

  # standalone redis = 1 VM, so ssh targets the deployment directly (no instance slug).
  # scp DOES need an instance target -> parse a real UUID slug (group/xxxxxxxx-xxxx-...),
  # which can't match the 'Using environment https://...' banner or an IP.
  line "0.0  redis instance slug (only needed for scp)"
  local RI
  RI=$(g_dir -d "$REDIS_DEP" instances 2>/dev/null \
        | grep -oE '[a-z][a-z0-9_-]*/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)
  echo "redis instance = ${RI:-<not parsed - ssh still works via -d>}"

  line "0.1  non-interactive ssh + captured stdout (redis; note the instance header)"
  g_dir -d "$REDIS_DEP" ssh -c 'hostname; id -un'

  line "0.2  passwordless sudo on the redis VM (expect: root)"
  g_dir -d "$REDIS_DEP" ssh -c 'sudo whoami'

  line "0.3  scp round-trip (bastion -> VM:/tmp -> bastion)"
  if [ -n "$RI" ]; then
    local ts; ts=$(date +%s); echo "ping $ts" > "$OUT/pf_test.txt"
    g_dir -d "$REDIS_DEP" scp "$OUT/pf_test.txt" "$RI":/tmp/pf_test.txt || echo "(upload scp errored)"
    g_dir -d "$REDIS_DEP" ssh -c 'cat /tmp/pf_test.txt'
    g_dir -d "$REDIS_DEP" scp "$RI":/tmp/pf_test.txt "$OUT/pf_back.txt" || echo "(download scp errored)"
    diff -q "$OUT/pf_test.txt" "$OUT/pf_back.txt" >/dev/null && echo SCP_ROUNDTRIP_OK || echo SCP_FAIL
  else
    echo "SCP_SKIPPED (no slug parsed); paste output of:  genesis @$ENV b -d $REDIS_DEP instances"
  fi

  line "0.4  cell reachable + tools (expect: root, then 3 paths)"
  g_cf ssh "$CELL_INSTANCE" -c 'sudo whoami; command -v nsenter; command -v lsns; command -v ss'

  line "0.5  cfdot works from a cell and returns actual-lrps JSON (via login-shell worker)"
  g_cf scp "$SELF" "$CELL_INSTANCE":/tmp/rcd.sh >/dev/null 2>&1 || echo "(scp worker failed)"
  g_cf ssh "$CELL_INSTANCE" -c 'sudo bash /tmp/rcd.sh _worker-cfdot > /tmp/rcd_pf.json 2>/tmp/rcd_pf.err; wc -c /tmp/rcd_pf.json; echo --STDERR--; head -2 /tmp/rcd_pf.err; echo --SAMPLE--; head -c 200 /tmp/rcd_pf.json'

  line "0.6  cf API + jq (bastion; non-interactive, hard timeout)"
  if command -v jq >/dev/null; then echo "jq=OK $(jq --version)"; else echo "jq=MISSING"; fi
  if cf target >/dev/null 2>&1; then
    echo "cf-login=OK"; cf target 2>/dev/null | grep -iE 'api endpoint|user'
  else
    echo "cf-login=FAIL (run: cf login / cf target)"
  fi
  local n; n=$(timeout 20 cf curl "/v3/apps?per_page=1" 2>/dev/null | jq -r '.pagination.total_results // "ERR"' 2>/dev/null)
  echo "apps-total=${n:-ERR}"
  { [ -n "$n" ] && [ "$n" != "ERR" ]; } && echo CF_API_OK || echo CF_API_FAIL

  echo; echo ">> report PASS/FAIL per check + the redis instance/dep and cell group"
}

# ------------------------------------------------- stages (built stepwise) ---
cmd_inventory(){ die "inventory: implemented in a later step"; }

# merge-orphaned: combine all per-scan orphaned snapshots -> $OUT/orphaned_merged.tsv
# A redis with 0 consumers in EVERY scan (count == total scans) is flagged truly_orphaned=YES.
cmd_merge_orphaned(){
  local dir="$OUT/orphaned"
  local files; files=$(ls "$dir"/orphaned-*.tsv 2>/dev/null || true)
  [ -z "$files" ] && die "no orphaned scan files in $dir (run some scans first)"
  local nscans; nscans=$(printf '%s\n' "$files" | grep -c .)
  local out="$OUT/orphaned_merged.tsv"
  printf 'redis_deployment\tscans_with_0_consumers\ttotal_scans\ttruly_orphaned\n' > "$out"
  # shellcheck disable=SC2086
  grep -hv '^redis_deployment' $files | cut -f1 | sort | uniq -c \
    | awk -v n="$nscans" '{print $2"\t"$1"\t"n"\t"($1==n?"YES":"no")}' | sort -k4,4r -k2,2rn >> "$out"
  echo "merged $nscans scan(s) -> $out"
  column -t -s$'\t' "$out" 2>/dev/null || cat "$out"
}

# run: full estate sweep -> $OUT/redis_consumers.txt
#   discover all redis/valkey deployments -> census each -> sweep cells -> resolve -> classify -> report
#   RCD_RESUME=1  keeps existing 02/03 files and skips deployments already censused
#   --redis <dep> runs the whole pipeline for a single deployment (testing)
cmd_run(){
  echo "== redis->valkey consumer discovery :: full run =="
  # Redis only by default -- valkey is the migration TARGET, not a consumer source, so it's
  # noise at discovery time. Set RCD_INCLUDE_VALKEY=1 to also sweep valkey (e.g. post-migration).
  local pat='redis'; [ -n "${RCD_INCLUDE_VALKEY:-}" ] && pat='redis|valkey'
  local deps
  if [ -n "$REDIS_DEP" ]; then
    deps="$REDIS_DEP"
  else
    deps=$(g_dir deployments 2>/dev/null \
      | grep -oE '[a-z][a-z0-9_-]*-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' \
      | grep -iE "$pat" | sort -u)
  fi
  [ -z "$deps" ] && die "no redis deployments found (via genesis @$ENV b deployments)"
  local total; total=$(printf '%s\n' "$deps" | grep -c .)
  echo "discovered $total redis deployment(s)${RCD_INCLUDE_VALKEY:+ (incl. valkey)}"

  [ -z "${RCD_RESUME:-}" ] && rm -f "$OUT/02_conns.tsv" "$OUT/03_cellmap.tsv"

  local par="${RCD_PAR:-8}"
  echo "== phase 1/2: census ALL $total redis CONCURRENTLY (par=$par; each isolated; failures skip, never abort) =="
  local i=0 d DEPS=()
  mapfile -t DEPS < <(printf '%s\n' "$deps")           # read into an array first; ssh in the loop
  local f="$OUT/02_conns.tsv"
  # fresh header on a normal run; keep the existing file (and skip done deps) when resuming
  if [ -n "${RCD_RESUME:-}" ] && [ -s "$f" ]; then
    echo "resume: keeping existing $f; already-censused redis will be skipped"
  else
    printf 'env\tredis_dep\tredis_ip\tredis_port\tpeer_ip\tpeer_port\n' > "$f"
  fi
  local cdir="$OUT/.census"; rm -rf "$cdir"; mkdir -p "$cdir"
  local launched=0 skipped=0
  for d in "${DEPS[@]}"; do
    [ -z "$d" ] && continue
    i=$((i+1))
    if [ -n "${RCD_RESUME:-}" ] && grep -qF -- $'\t'"$d"$'\t' "$f"; then   # whole field, not substring
      echo "[$i/$total] census $d :: SKIP (already censused)"; skipped=$((skipped+1)); continue
    fi
    # throttle to RCD_PAR concurrent censuses
    while [ "$(jobs -rp | wc -l)" -ge "$par" ]; do sleep 0.3; done
    echo "[$i/$total] census $d (queued)"
    _census_one "$d" "$cdir/$d.tsv" &
    launched=$((launched+1))
  done
  wait
  cat "$cdir"/*.tsv 2>/dev/null >> "$f"                 # merge per-redis results after the barrier
  # complete redis_ip -> deployment map (covers IDLE redis too, so static_ref_target resolves).
  local ipmap="$OUT/redis_ips.tsv"
  [ -n "${RCD_RESUME:-}" ] || : > "$ipmap"              # fresh unless resuming
  cat "$cdir"/*.ipmap 2>/dev/null >> "$ipmap"
  [ -s "$ipmap" ] && sort -u "$ipmap" -o "$ipmap"
  echo "== census pass: $launched censused (par=$par), $skipped skipped of $total =="

  # orphaned snapshot: every discovered redis with 0 live connections THIS scan (timestamped).
  # Merge across days (merge-orphaned) to find redis unused in EVERY scan = truly orphaned.
  mkdir -p "$OUT/orphaned"
  local ts; ts=$(date -u +%Y%m%d-%H%M%S 2>/dev/null || echo unknown)
  local ofile="$OUT/orphaned/orphaned-$ts.tsv"
  printf 'redis_deployment\tlive_connections\tscan_utc\n' > "$ofile"
  local norph=0 c
  for d in "${DEPS[@]}"; do
    [ -z "$d" ] && continue
    c=$(awk -F'\t' -v dep="$d" 'NR>1 && $2==dep{n++} END{print n+0}' "$OUT/02_conns.tsv" 2>/dev/null)
    if [ "${c:-0}" -eq 0 ]; then printf '%s\t0\t%s\n' "$d" "$ts" >> "$ofile"; norph=$((norph+1)); fi
  done
  echo "== orphaned this scan: $norph redis with 0 consumers -> $ofile =="

  local nconn=0; [ -s "$OUT/02_conns.tsv" ] && nconn=$(($(wc -l < "$OUT/02_conns.tsv") - 1))
  echo "== census complete: $nconn live connection(s) across $total redis =="
  if [ "$nconn" -le 0 ]; then
    echo "no live client connections found -> nothing to sweep."
    echo "  (all redis idle/orphaned, or consumer apps aren't holding connections - see cf apps/logs & ASGs)"
    return 0
  fi

  echo "== phase 2/2: sweep all diego-cells that appeared, then resolve/classify =="
  cmd_sweep || echo "  !! sweep had errors (continuing)"
  cmd_resolve  || die "resolve failed"
  cmd_classify || die "classify failed"
  cmd_report
  echo; echo "== done :: $OUT/redis_consumers.txt =="
  api_errors_check "run" || exit 3
}

# reclassify: re-run phase 2 (sweep -> resolve -> classify -> report) from an EXISTING
# 02_conns.tsv, WITHOUT re-scanning any redis. Use this to re-derive the report after a
# long census (e.g. widened classification, added columns) -- the slow redis census is reused.
# Sweep is parallel (RCD_PAR) so this is fast.
cmd_reclassify(){
  [ -s "$OUT/02_conns.tsv" ] || die "no $OUT/02_conns.tsv to reclassify (run census/run first, or point <output-dir> at a prior scan)"
  local nconn; nconn=$(($(wc -l < "$OUT/02_conns.tsv") - 1))
  echo "== reclassify from existing 02_conns.tsv: $nconn connection(s), no redis re-scan =="
  cmd_sweep || echo "  !! sweep had errors (continuing)"
  cmd_resolve  || die "resolve failed"
  cmd_classify || die "classify failed"
  cmd_report
  echo; echo "== done :: $OUT/redis_consumers.txt =="
  api_errors_check "reclassify" || exit 3
}

# _scan_app_static <app_guid> <outfile>: STEP-3 per-app worker (parallel-safe). Fetch the app's
# env vars + reconstructed manifest and flag a static redis/valkey reference. Unlike the backward
# classify (which anchors on a specific redis IP), the forward scan asks "does this app hardcode
# ANY redis?" -> generic pattern. Writes a row ONLY if a static ref is found:
#   app_guid \t static_ref(env-var|manifest) \t static_ref_target(host(s), ; -joined)
_scan_app_static(){
  local ag="$1" out="$2"
  local gpat='(redis|valkey)s?://|(REDIS|VALKEY)[_A-Z0-9]*(HOST|HOSTNAME|URL|URI|ADDR|ENDPOINT|SERVER|NODE|PORT)'
  local env man sr="" tgt=""
  local e errf; errf="$(dirname "$out")/../.env_errors"
  # Both per-app bodies hold USER content. Read them with `cf curl --output FILE`: on stdout the CLI runs the body through
  # its translation templates and PANICS on a value containing {{...}} ("function X not defined", cf 8.14; NP 2026-12-05,
  # two apps "empty response" on every scan). --output writes the raw body and skips that path.
  env=$(cf_raw "/v3/apps/$ag/environment_variables" "$out.env"); e=$(api_err "$env")
  [ -n "$e" ] && { sleep 1; env=$(cf_raw "/v3/apps/$ag/environment_variables" "$out.env"); e=$(api_err "$env"); }   # one retry
  rm -f "$out.env"
  [ -n "$e" ] && { printf '%s\t%s\n' "$ag" "$e" >> "$errf"; return 0; }      # unreadable env: recorded, NOT treated as "no static ref"
  man=$(cf_raw "/v3/apps/$ag/manifest" "$out.man"); e=$(man_err "$man"); rm -f "$out.man"   # YAML endpoint: man_err, not api_err
  [ -n "$e" ] && { printf '%s\t%s\n' "$ag" "$e" >> "$(dirname "$out")/../.man_errors"; man=""; }
  env=$(_exempt_env "$env"); man=$(_exempt_man "$man")   # exempt names count for nothing, from here on
  local keys=""
  if printf '%s' "$env" | grep -qiE "$gpat" 2>/dev/null; then sr="env-var"
  elif printf '%s' "$man" | grep -qiE "$gpat" 2>/dev/null; then sr="manifest"
  else keys=$(_redis_keys "$env"); [ -n "$keys" ] && sr="env-key"; fi   # a variable NAMED after redis, value not host-like
  [ -z "$sr" ] && return 0                              # no static redis ref -> nothing to record
  if [ "$sr" = env-key ]; then tgt="key:$keys"
  else tgt=$( { _extract_redis_hosts "$env"; _extract_redis_hosts "$man"; } | awk 'NF' | sort -u | paste -sd';' - ); fi
  printf '%s\t%s\t%s\n' "$ag" "$sr" "$tgt" >> "$out"
}

# ---------------------------------------------------------------- forward scan ---
# scan-apps: FORWARD scan. Enumerate ALL apps via the CF API and record which DECLARE redis usage
# (cf-bind / static-ref) -- regardless of whether they hold a live connection. Complements the
# backward (redis->connection) scan: `merge` then joins the two and adds a live_connection column.
# CF-API ONLY (no genesis/bosh) -- uses the CURRENT `cf` login, which must be able to read env vars
# (full cloud_controller.admin or Space Developer). <env> is only a label here.
#
# Outputs: app_base.tsv (apps), fwd_redis_si.tsv (redis SIs), fwd_binds.tsv (cf-bind pairs),
# fwd_static.tsv (apps with a static redis ref). Steps 1-2 are bulk list calls; step 3 is one
# env + one manifest curl per app (parallel, RCD_PAR) -- the slow phase at 5-6k apps.
cmd_scan_apps(){
  command -v jq >/dev/null || die "jq required on the bastion"
  timeout 30 cf curl "/v3/apps?per_page=1" >/dev/null 2>&1 || die "cf not logged in / not targeted (scan-apps uses the current cf session)"
  echo "scan-apps :: forward scan (CF API, current cf target)"
  local before="$OUT/fwd_static.before-only-static.tsv"
  if [ -n "$ONLY_STATIC" ]; then   # preconditions BEFORE anything of the earlier scan is removed (review 2026-11-30, 1/9)
    [ -s "$OUT/app_base.tsv" ] && [ -s "$OUT/fwd_static.tsv" ] || die "scan-apps --only-static: needs app_base.tsv and fwd_static.tsv of an earlier scan in $OUT"
    [ -e "$OUT/fwd_static.INCOMPLETE" ] && die "scan-apps --only-static: the earlier scan was INCOMPLETE ($(cat "$OUT/fwd_static.INCOMPLETE")) -- apps whose env was unreadable have no row to redo; re-run the full scan with a role that can read env vars"
  fi
  # --retry-errors (2026-12-05): a scan of 5.5k apps lost 2 to API timeouts and the only cure was the whole 20-minute
  #   step again. This redoes step 3 for the apps in .env_errors / .man_errors only, and fwd_static.tsv becomes the old
  #   rows of every other app + the new rows. Preconditions and the retry list come BEFORE the markers are removed.
  local retry="$OUT/.retry.lst" prevstat="$OUT/.fwd_static.prev" gone="$OUT/.env_gone"
  if [ -n "$RETRY_ERRORS" ]; then
    [ -s "$OUT/app_base.tsv" ] && [ -s "$OUT/fwd_static.tsv" ] || die "scan-apps --retry-errors: needs app_base.tsv and fwd_static.tsv of an earlier scan in $OUT"
    { [ -s "$OUT/.env_errors" ] || [ -s "$OUT/.man_errors" ]; } || { [ -e "$OUT/fwd_static.INCOMPLETE" ] && die "scan-apps --retry-errors: fwd_static.INCOMPLETE is there but no .env_errors list -- run the full scan-apps"
      echo "scan-apps --retry-errors: nothing to retry (no .env_errors / .man_errors from the earlier scan)"; return 0; }
    # the apps to redo: every guid of both lists that app_base still knows (deleted since the scan = gone, rows dropped)
    cat "$OUT/.env_errors" "$OUT/.man_errors" 2>/dev/null | tr -d '\r' | cut -f1 | grep . | LC_ALL=C sort -u > "$retry.all"
    awk -F'\t' 'FILENAME==ARGV[1] { if (FNR>1) known[$2]=1; next } ($1 in known) { print "x\t" $1 "\t-" }' "$OUT/app_base.tsv" "$retry.all" > "$retry"
    awk -F'\t' 'FILENAME==ARGV[1] { if (FNR>1) known[$2]=1; next } !($1 in known) { print $1 "\tnot in app_base.tsv (deleted since the scan)" }' "$OUT/app_base.tsv" "$retry.all" > "$gone"
    cp "$OUT/fwd_static.tsv" "$prevstat"
    [ -s "$OUT/.env_errors" ] && mv "$OUT/.env_errors" "$OUT/.env_errors.before-retry"; [ -s "$OUT/.man_errors" ] && mv "$OUT/.man_errors" "$OUT/.man_errors.before-retry"
    echo "scan-apps --retry-errors: steps 1-2 kept; step 3 redone for the $(grep -c . "$retry") app(s) whose env/manifest read failed ($(grep -c . "$gone") gone since the scan); the earlier lists are kept as .env_errors.before-retry / .man_errors.before-retry"
  fi
  rm -f "$OUT/.api_errors" "$OUT/.env_errors" "$OUT/.man_errors" "$OUT/fwd_static.INCOMPLETE"
  exempt_note scan-apps

  if [ -n "$RETRY_ERRORS" ]; then local out="$retry"
  elif [ -z "$ONLY_STATIC" ]; then
  # orgs: guid -> name
  declare -A ORG_NAME
  local og on
  while IFS=$'\t' read -r og on; do [ -n "$og" ] && ORG_NAME["$og"]="$on"; done < <(
    cf_paginate "/v3/organizations?per_page=200" | jq -r '[.guid, .name] | @tsv')
  api_errors_check "scan-apps (organizations)" || die "scan-apps aborted: the CF API rejected the organizations query"
  echo "scan-apps: ${#ORG_NAME[@]} org(s)"

  # spaces: guid -> space_name \t org_name
  declare -A SPACE_INFO
  local sg sn sog
  while IFS=$'\t' read -r sg sn sog; do
    [ -n "$sg" ] && SPACE_INFO["$sg"]="$sn"$'\t'"${ORG_NAME[$sog]:-?}"
  done < <(cf_paginate "/v3/spaces?per_page=200" | jq -r '[.guid, .name, .relationships.organization.data.guid] | @tsv')
  api_errors_check "scan-apps (spaces)" || die "scan-apps aborted: the CF API rejected the spaces query"
  echo "scan-apps: ${#SPACE_INFO[@]} space(s)"

  # apps: guid, name, space, platform -> app_base.tsv
  # platform (2026-10-23): from the app's lifecycle stack -- windows* = windows, cflinuxfs* or a docker
  # lifecycle = linux, anything else '?' (never blank: a blank last column collapses under tab-split reads).
  # Before this, platform came from the backward scan only, so a Windows app with no live connection was
  # never known as Windows; merge now prefers this column and falls back to the backward value.
  local out="$OUT/app_base.tsv"
  printf 'env\tapp_guid\tapp_name\tspace\torg\tplatform\n' > "$out"
  # five fields per app: a null anywhere (no space, no lifecycle) must not shift the others, so every field is
  # defaulted to "-" in jq and the record is joined with \037, never read tab-split (review 2026-10-23, row 4)
  local ag an asg ltype lstack plat info spn orgn n=0 nwin=0 nlin=0 nunk=0
  while IFS=$'\037' read -r ag an asg ltype lstack; do
    [ -z "$ag" ] || [ "$ag" = "-" ] && continue
    info="${SPACE_INFO[$asg]:-}"
    if [ -n "$info" ]; then IFS=$'\t' read -r spn orgn <<< "$info"; else spn="?"; orgn="?"; fi
    case "$lstack" in [Ww]indows*) plat="windows"; nwin=$((nwin+1));; cflinuxfs*) plat="linux"; nlin=$((nlin+1));;
      *) if [ "$ltype" = docker ]; then plat="linux"; nlin=$((nlin+1)); else plat="?"; nunk=$((nunk+1)); fi;; esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ENV" "$ag" "$an" "$spn" "$orgn" "$plat" >> "$out"
    n=$((n+1))
  done < <(cf_paginate "/v3/apps?per_page=200" | jq -r '[(.guid // "-"), ((.name // "-") | tostring | gsub("[\t\r\n]"; " ")), (.relationships.space.data.guid? // "-"), (.lifecycle.type? // "-"), (.lifecycle.data.stack? // "-")] | map(if . == "" then "-" else . end) | join("\u001f")')

  api_errors_check "scan-apps (orgs/spaces/apps)" || die "scan-apps aborted: the CF API rejected a list query -- the app inventory would be incomplete"
  local total; total=$(timeout 30 cf curl "/v3/apps?per_page=1" 2>/dev/null | jq -r '.pagination.total_results // "?"' 2>/dev/null)
  echo "scan-apps: enumerated $n app(s) -> $out"
  echo "scan-apps: platform from the app's stack: $nwin windows, $nlin linux, $nunk unknown (of $n)"
  echo "scan-apps: CF API reports total_results=$total  (should match $n)"

  # STEP 2: cf-bind detection. redis offering -> plans -> service instances -> app bindings.
  local roff="${RCD_REDIS_OFFERING:-redis}"
  local off_guids; off_guids=$(cf_paginate "/v3/service_offerings?names=$roff&per_page=200" | jq -r '.guid' | paste -sd, -)
  [ -z "$off_guids" ] && die "no service offering named '$roff' (set RCD_REDIS_OFFERING=... if it differs)"
  local plan_guids; plan_guids=$(cf_paginate "/v3/service_plans?service_offering_guids=$off_guids&per_page=200" | jq -r '.guid' | paste -sd, -)
  [ -z "$plan_guids" ] && die "no service plans for offering '$roff'"
  echo "scan-apps: offering '$roff' -> $(printf '%s' "$plan_guids" | tr ',' '\n' | grep -c .) plan(s)"

  # redis service instances: si_guid -> si_name \t si_space \t si_org (space/org via SPACE_INFO).
  # Also dump every SI + its last_operation to fwd_redis_si.tsv -- a SI here with no matching BOSH
  # deployment (or a non-succeeded state) is an orphaned/dead service (merge flags it).
  declare -A REDIS_SI
  local siout="$OUT/fwd_redis_si.tsv"
  printf 'service_instance_guid\tredis_service_name\tredis_service_space\tredis_service_org\tlast_op_type\tlast_op_state\n' > "$siout"
  local sig sin sisg sispace siorg siopt siops n_si=0
  while IFS=$'\t' read -r sig sin sisg siopt siops; do
    [ -z "$sig" ] && continue
    info="${SPACE_INFO[$sisg]:-}"
    if [ -n "$info" ]; then IFS=$'\t' read -r sispace siorg <<< "$info"; else sispace="?"; siorg="?"; fi
    REDIS_SI["$sig"]="$sin"$'\t'"$sispace"$'\t'"$siorg"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$sig" "$sin" "$sispace" "$siorg" "$siopt" "$siops" >> "$siout"
    n_si=$((n_si+1))
  done < <(cf_paginate "/v3/service_instances?service_plan_guids=$plan_guids&per_page=200" | jq -r '[.guid, .name, .relationships.space.data.guid, (.last_operation.type//""), (.last_operation.state//"")] | @tsv')
  echo "scan-apps: $n_si redis service instance(s) -> $siout"

  # cf-bind pairs: list ALL app bindings once, keep those whose SI is a redis SI -> fwd_binds.tsv
  local bout="$OUT/fwd_binds.tsv"
  printf 'app_guid\tservice_instance_guid\tredis_service_name\tredis_service_space\tredis_service_org\n' > "$bout"
  local bapp bsi nb=0
  while IFS=$'\t' read -r bapp bsi; do
    [ -z "$bapp" ] && continue
    [ -z "${REDIS_SI[$bsi]:-}" ] && continue          # binding is not to a redis SI -> skip
    printf '%s\t%s\t%s\n' "$bapp" "$bsi" "${REDIS_SI[$bsi]}" >> "$bout"
    nb=$((nb+1))
  done < <(cf_paginate "/v3/service_credential_bindings?type=app&per_page=200" | jq -r '[.relationships.app.data.guid, .relationships.service_instance.data.guid] | @tsv')
  echo "scan-apps: $nb cf-bind app<->redis binding(s) -> $bout"

  api_errors_check "scan-apps (bulk lists)" || die "scan-apps aborted: the CF API rejected a list query -- apps/bindings would be incomplete"
  else
    # --only-static (2026-11-30): steps 1-2 are kept from the earlier scan; step 3 is redone for the apps that
    # earlier scan found a static ref on -- the only ones an exemption can change (it removes refs, never adds).
    # The full scan's file is kept ONCE and never overwritten; the apps to redo are the union of it and the current
    # file, so a list that later SHRINKS (REDIS_PORT taken out) re-judges an app an earlier --only-static dropped.
    [ -e "$before" ] || cp "$OUT/fwd_static.tsv" "$before"
    local out="$OUT/.only-static.lst"
    awk -F'\t' 'FNR>1 { sub(/\r$/,""); if ($1!="" && !seen[$1]++) print "x\t" $1 "\t-" }' "$before" "$OUT/fwd_static.tsv" > "$out"
    echo "scan-apps --only-static: steps 1-2 kept; step 3 redone for the $(wc -l < "$out" | tr -d ' ') app(s) of the full scan's fwd_static.tsv (kept as $(basename "$before"))"
  fi

  # STEP 3: per-app static-ref (env vars / manifest). One env + one manifest curl per app, run as a
  # bounded pool (RCD_PAR). NEEDS a cf role that can read env vars (full admin / Space Developer);
  # a read-only/auditor role silently yields no static refs. At 5-6k apps this is the slow phase.
  timeout 20 cf oauth-token >/dev/null 2>&1 || true      # refresh token once before fanning out
  local par="${RCD_PAR:-8}" sdir="$OUT/.static"; rm -rf "$sdir"; mkdir -p "$sdir"
  local _e sag _rest i=0
  while IFS=$'\t' read -r _e sag _rest; do
    [ "$_e" = env ] && continue
    [ -z "$sag" ] && continue
    i=$((i+1))
    while [ "$(jobs -rp | wc -l)" -ge "$par" ]; do sleep 0.2; done
    _scan_app_static "$sag" "$sdir/$sag.tsv" &
  done < "$out"
  wait
  local sout="$OUT/fwd_static.tsv" tot="$i"
  if [ -n "$RETRY_ERRORS" ]; then
    # an app the retry found deleted is gone, not unreadable: out of the error list, its old rows dropped with the others
    local ngone_now=0
    if [ -s "$OUT/.env_errors" ] && grep -q 'CF-ResourceNotFound' "$OUT/.env_errors"; then
      ngone_now=$(grep -c 'CF-ResourceNotFound' "$OUT/.env_errors"); grep 'CF-ResourceNotFound' "$OUT/.env_errors" >> "$gone"
      grep -v 'CF-ResourceNotFound' "$OUT/.env_errors" > "$OUT/.env_errors.keep" || true; mv "$OUT/.env_errors.keep" "$OUT/.env_errors"; fi
    # old rows of every app NOT retried and not gone + the new rows; temp file, then one move. The group must end in
    # success even when no retried app has a reference (cat of no file exits 1; the move would be skipped and the old file kept)
    { printf 'app_guid\tstatic_ref\tstatic_ref_target\n'
      awk -F'\t' 'FILENAME==ARGV[1] { r[$1]=1; next } FNR>1 && !($1 in r)' "$retry.all" "$prevstat"
      cat "$sdir"/*.tsv 2>/dev/null; true; } > "$sout.tmp" && mv "$sout.tmp" "$sout"
    tot=$(($(wc -l < "$OUT/app_base.tsv") - 1)); local ngone nstill=0; ngone=$(grep -c . "$gone" || true)
    [ -s "$OUT/.env_errors" ] && nstill=$(wc -l < "$OUT/.env_errors" | tr -d ' ')
    echo "scan-apps --retry-errors: $i app(s) retried, $ngone gone since the scan (rows dropped; list: $(basename "$gone")), $(( i - nstill - ngone_now )) read now, $nstill still unreadable"
    rm -f "$retry" "$retry.all" "$prevstat"
  else
    printf 'app_guid\tstatic_ref\tstatic_ref_target\n' > "$sout"
    cat "$sdir"/*.tsv 2>/dev/null >> "$sout"
  fi
  local nstat; nstat=$(($(wc -l < "$sout") - 1))
  echo "scan-apps: checked $i app(s) for static refs (par=$par), $nstat with a static redis ref -> $sout"
  local nenv=0 nman=0; [ -s "$OUT/.env_errors" ] && nenv=$(wc -l < "$OUT/.env_errors" | tr -d ' '); [ -s "$OUT/.man_errors" ] && nman=$(wc -l < "$OUT/.man_errors" | tr -d ' ')
  [ "$nman" -gt 0 ] && echo "scan-apps: note -- manifest unreadable for $nman app(s) (env was read; static-ref from env still valid)${RETRY_ERRORS:+ -- scan-apps --retry-errors again later}"
  if [ "$nenv" -gt 0 ]; then
    printf '%s app(s) of %s: environment unreadable\t%s\n' "$nenv" "$tot" "$(cut -f2 "$OUT/.env_errors" | sort | uniq -c | sort -rn | head -1 | sed 's/^ *//')" > "$OUT/fwd_static.INCOMPLETE"
    echo "!! scan-apps: environment UNREADABLE for $nenv of $tot app(s) -- static_ref results are INCOMPLETE${RETRY_ERRORS:+ (scan-apps --retry-errors again, or a smaller RCD_PAR)}" >&2
    echo "   most common reason: $(cut -f2 "$OUT/.env_errors" | sort | uniq -c | sort -rn | head -1 | sed 's/^ *//')" >&2
    echo "   (reading env vars needs cloud_controller.admin or Space Developer; admin_read_only is denied)" >&2
    exit 3
  fi
}

# list-redis: authoritative BOSH redis deployment list -> $OUT/redis_deployments.tsv
# (redis_deployment, service_instance_guid). This is the ONLY source of truth for "the redis
# actually exists" -- CF's last_operation can say 'succeeded' while the BOSH deployment is gone
# (a ghost SI). The merge compares the forward CF SIs against this: a CF SI whose guid is not here
# = ghost redis. One genesis call; fast.
cmd_list_redis(){
  local pat='redis'; [ -n "${RCD_INCLUDE_VALKEY:-}" ] && pat='redis|valkey'
  local out="$OUT/redis_deployments.tsv"
  printf 'redis_deployment\tservice_instance_guid\n' > "$out"
  local d si n=0
  while IFS= read -r d; do
    [ -z "$d" ] && continue
    si=""; [ "${#d}" -ge 36 ] && si="${d: -36}"        # last 36 chars = CF service-instance GUID
    printf '%s\t%s\n' "$d" "$si" >> "$out"
    n=$((n+1))
  done < <(g_dir deployments 2>/dev/null \
    | grep -oE '[a-z][a-z0-9_-]*-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' \
    | grep -iE "$pat" | sort -u)
  echo "list-redis: $n redis deployment(s) -> $out"
}

# scan-ups: USER-PROVIDED services that carry copied redis credentials ("a sticky note with a
# Redis address on it"). A UPS provisions nothing, so it is invisible to scan-apps (not a redis-plan
# SI) and to classify (the app's env has no REDIS_* key -- the creds arrive via VCAP_SERVICES); such
# consumers used to surface only as live connections with method=unknown. This step enumerates every
# UPS, reads its credentials, matches them against OUR redis (IP from backward/redis_ips.tsv,
# deployment name, SI guid) and records which apps are bound to it.
#   -> fwd_ups.tsv : app_guid  ups_guid  ups_name  ups_space  ups_org  target  redis_si_guid  kind
#      kind = ours      : points at one of our redis  (merge: method "static-ref: ups", target = UPS name)
#             external  : redis-shaped creds (redis:// URL / port 6379|16379) but not one of ours
#      app_guid blank   : UPS exists but nothing is bound to it (standing copied credentials)
# Needs a role that can read UPS credentials (admin / SpaceDeveloper): /v3/service_instances/:guid/credentials.
# Run after scan-apps + list-redis (+ run, for the IP map); re-run merge afterwards.
cmd_scan_ups(){
  timeout 30 cf curl "/v3/apps?per_page=1" >/dev/null 2>&1 || die "cf not logged in / not targeted (scan-ups uses the current cf session)"
  local sif="$OUT/fwd_redis_si.tsv" depf="$OUT/redis_deployments.tsv" ipsf="$PATH_BASE/backward/redis_ips.tsv"
  [ -s "$sif" ]  || die "scan-ups: $sif missing -> run: scan-apps first"
  [ -s "$depf" ] || die "scan-ups: $depf missing -> run: list-redis first"
  [ -s "$ipsf" ] || echo "scan-ups: note -- $ipsf absent (no backward scan yet): matching by deployment name / SI guid only, not by IP" >&2
  : > "$OUT/.api_errors"
  echo "scan-ups :: user-provided services with redis credentials (CF API, current cf target)"

  # space -> "space\torg" (same lookup scan-apps uses), and the three ways a UPS can name our redis
  declare -A SPACE_INFO ORG_NAME DEP_OF_SI SI_OF_IP SI_OF_DEP
  local g n
  while IFS=$'\t' read -r g n; do [ -n "$g" ] && ORG_NAME["$g"]="$n"; done \
    < <(cf_paginate "/v3/organizations?per_page=200" | jq -r '[.guid, .name] | @tsv')
  local og
  while IFS=$'\t' read -r g n og; do [ -n "$g" ] && SPACE_INFO["$g"]="$n"$'\t'"${ORG_NAME[$og]:-?}"; done \
    < <(cf_paginate "/v3/spaces?per_page=200" | jq -r '[.guid, .name, .relationships.organization.data.guid] | @tsv')
  api_errors_check "scan-ups (orgs/spaces)" || die "scan-ups aborted: the CF API rejected a list query"
  local d si ip
  while IFS=$'\t' read -r d si; do [ "$d" = redis_deployment ] && continue; [ -n "$si" ] && { DEP_OF_SI["$si"]="$d"; SI_OF_DEP["$d"]="$si"; }; done < "$depf"
  [ -s "$ipsf" ] && while IFS=$'\t' read -r d ip; do [ -z "$ip" ] && continue; [ "${#d}" -ge 36 ] && SI_OF_IP["$ip"]="${d: -36}"; done < "$ipsf"

  local out="$OUT/fwd_ups.tsv"
  printf 'app_guid\tups_guid\tups_name\tups_space\tups_org\ttarget\tredis_si_guid\tkind\n' > "$out"
  local ug un usg usp uorg creds e kind target tsi hosts h apps a nups=0 nours=0 next=0 nunread=0 nunbound=0
  while IFS=$'\t' read -r ug un usg; do
    [ -z "$ug" ] && continue
    nups=$((nups+1))
    local UNK2=$'?\t?'; IFS=$'\t' read -r usp uorg <<< "${SPACE_INFO[$usg]:-$UNK2}"
    creds=$(timeout 20 cf curl "/v3/service_instances/$ug/credentials" 2>/dev/null)
    e=$(api_err "$creds")
    if [ -n "$e" ]; then api_fail "ups credentials $un ($ug)" "$e"; nunread=$((nunread+1)); continue; fi
    kind=""; target=""; tsi=""
    # 1) one of OUR redis: by IP (anchored), by deployment name (.bosh DNS), by SI guid
    if [ "${#SI_OF_IP[@]}" -gt 0 ]; then for ip in "${!SI_OF_IP[@]}"; do
      printf '%s' "$creds" | grep -qE "$(ip_re "$ip")" && { kind="ours"; target="$ip"; tsi="${SI_OF_IP[$ip]}"; break; }
    done; fi
    if [ -z "$kind" ]; then for d in "${!SI_OF_DEP[@]}"; do
      printf '%s' "$creds" | grep -qF "$d" && { kind="ours"; target="$d"; tsi="${SI_OF_DEP[$d]}"; break; }
    done; fi
    if [ -z "$kind" ]; then for si in "${!DEP_OF_SI[@]}"; do
      printf '%s' "$creds" | grep -qF "$si" && { kind="ours"; target="$si"; tsi="$si"; break; }
    done; fi
    # 2) redis-shaped but not ours (external redis / a redis we have no deployment for)
    if [ -z "$kind" ]; then
      hosts=$(_extract_redis_hosts "$creds" | head -1)
      if [ -n "$hosts" ]; then kind="external"; target="$hosts"
      elif printf '%s' "$creds" | grep -qE '"port"[[:space:]]*:[[:space:]]*"?(6379|16379)"?'; then
        kind="external"; target=$(printf '%s' "$creds" | jq -r '.host // .hostname // .address // "?"' 2>/dev/null)
      fi
    fi
    [ -z "$kind" ] && continue                      # not redis-related -> ignore
    [ "$kind" = ours ] && nours=$((nours+1)) || next=$((next+1))
    apps=$(cf_paginate "/v3/service_credential_bindings?type=app&service_instance_guids=$ug&per_page=200" | jq -r '.relationships.app.data.guid') || apps=""
    if [ -z "$apps" ]; then
      nunbound=$((nunbound+1))
      printf '\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ug" "$un" "$usp" "$uorg" "$target" "${tsi:-?}" "$kind" >> "$out"
    else
      while IFS= read -r a; do [ -n "$a" ] && printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$a" "$ug" "$un" "$usp" "$uorg" "$target" "${tsi:-?}" "$kind" >> "$out"; done <<< "$apps"
    fi
  done < <(cf_paginate "/v3/service_instances?type=user-provided&per_page=200" | jq -r '[.guid, .name, .relationships.space.data.guid] | @tsv')

  echo "scan-ups: $nups user-provided service(s) inspected"
  echo "scan-ups: $nours point at OUR redis, $next at an external/unknown redis, $nunbound of those have no app bound, $nunread unreadable -> $out"
  api_errors_check "scan-ups" || { echo "   UPS marked unreadable are NOT 'no redis' -- re-run with a role that can read UPS credentials" >&2; exit 3; }
}

# ghosts: cross-reference CF redis service instances (scan-apps) against BOSH deployments
# (list-redis). Catches what neither side sees alone:
#   GHOST-SI          : a CF service instance with NO BOSH deployment (CF says 'succeeded' but the
#                       redis is gone). If it has bound apps, those are dangling bindings.
#   ORPHAN-DEPLOYMENT : a BOSH redis deployment with NO CF service instance.
# Needs $OUT/fwd_redis_si.tsv (scan-apps) and $OUT/redis_deployments.tsv (list-redis).
cmd_ghosts(){
  local sif="$OUT/fwd_redis_si.tsv" depf="$OUT/redis_deployments.tsv" bindf="$OUT/fwd_binds.tsv"
  [ -s "$sif" ]  || die "no $sif -- run: scan-apps <env> $OUT   first"
  [ -s "$depf" ] || die "no $depf -- run: list-redis <env> $OUT   first"
  local out="$OUT/ghost_redis.tsv"
  printf 'kind\tservice_instance_guid\tredis_service_name\tspace\torg\tlast_op_state\tbound_app_count\n' > "$out"

  declare -A DEP_SI CF_SI BIND_CT
  local dname dsi sig sin ssp sorg _t sst bapp bsi
  while IFS=$'\t' read -r dname dsi; do [ "$dname" = redis_deployment ] && continue; [ -n "$dsi" ] && DEP_SI["$dsi"]=1; done < "$depf"
  while IFS=$'\t' read -r sig _t; do [ "$sig" = service_instance_guid ] && continue; [ -n "$sig" ] && CF_SI["$sig"]=1; done < "$sif"
  if [ -s "$bindf" ]; then
    while IFS=$'\t' read -r bapp bsi _t; do
      [ "$bapp" = app_guid ] && continue
      [ -n "$bsi" ] && BIND_CT["$bsi"]=$(( ${BIND_CT["$bsi"]:-0} + 1 ))
    done < "$bindf"
  fi

  # GHOST-SI: CF service instance with no BOSH deployment
  local g=0
  while IFS=$'\t' read -r sig sin ssp sorg _t sst; do
    [ "$sig" = service_instance_guid ] && continue
    [ -z "$sig" ] && continue
    [ -n "${DEP_SI[$sig]:-}" ] && continue                    # has a deployment -> healthy
    printf 'GHOST-SI\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sig" "$sin" "$ssp" "$sorg" "$sst" "${BIND_CT[$sig]:-0}" >> "$out"
    g=$((g+1))
  done < "$sif"

  # ORPHAN-DEPLOYMENT: BOSH redis deployment with no CF service instance
  local o=0
  while IFS=$'\t' read -r dname dsi; do
    [ "$dname" = redis_deployment ] && continue
    [ -z "$dsi" ] && continue
    [ -n "${CF_SI[$dsi]:-}" ] && continue
    printf 'ORPHAN-DEPLOYMENT\t%s\t%s\t\t\t\t\n' "$dsi" "$dname" >> "$out"
    o=$((o+1))
  done < "$depf"

  echo "ghosts: $g ghost SI(s) [CF, no BOSH deployment], $o orphaned deployment(s) [BOSH, no CF SI] -> $out"
  column -t -s$'\t' "$out" 2>/dev/null || cat "$out"
}

# merge: join the FORWARD scan (<base>/forward: app_base/fwd_binds/fwd_static/fwd_redis_si +
# list-redis's redis_deployments) with the BACKWARD scan (<base>/backward/06_classified.tsv) on
# (app_guid, service_instance_guid). Writes <base>/merged_report.csv where every app<->redis
# relationship carries: method, static_ref/target, platform, deployment_exists (ghost),
# live_connection, source.   merge <env> [--path <base>]   (base defaults to the current dir)
cmd_merge(){
  local base="$OUT" fwd="$OUT/forward" bwd="$OUT/backward"
  local appf="$fwd/app_base.tsv" bindf="$fwd/fwd_binds.tsv" statf="$fwd/fwd_static.tsv"
  local sif="$fwd/fwd_redis_si.tsv" depf="$fwd/redis_deployments.tsv"
  local clsf="$bwd/06_classified.tsv" ipsf="$bwd/redis_ips.tsv"
  # clear per-file check: say exactly what's missing and how to produce it
  local miss=""
  [ -s "$appf" ]  || miss="$miss\n  missing  $appf   -> run: scan-apps <env> --path $base"
  [ -s "$bindf" ] || miss="$miss\n  missing  $bindf   -> run: scan-apps <env> --path $base"
  [ -s "$statf" ] || miss="$miss\n  missing  $statf   -> run: scan-apps <env> --path $base"
  [ -s "$sif" ]   || miss="$miss\n  missing  $sif   -> run: scan-apps <env> --path $base"
  [ -s "$depf" ]  || miss="$miss\n  missing  $depf   -> run: list-redis <env> --path $base"
  if [ -n "$miss" ]; then printf 'ERROR: merge cannot run -- required file(s) not found:%b\n' "$miss" >&2; exit 1; fi
  exempt_note merge   # after the preconditions: a run that stops here must not leave env-exempt.applied behind
  # BACKWARD data is OPTIONAL: an env with zero live connections (e.g. a DR env) never produces
  # 06_classified.tsv -- the truthful merge is forward-only: every pair live_connection=no,
  # source=forward. Warn instead of dying so DR envs still get a merged_report.
  local fwd_only=""
  if [ ! -s "$clsf" ] || [ "$(wc -l < "$clsf")" -le 1 ]; then
    fwd_only=1
    echo "merge: NOTE -- no backward data ($clsf missing/empty: zero live connections, e.g. a DR env)."
    echo "merge:         forward-only merge: every pair will show live_connection=no, source=forward."
  fi
  [ -s "$fwd/fwd_static.INCOMPLETE" ] && echo "!! merge: the forward static-ref scan was INCOMPLETE ($(cut -f1 "$fwd/fwd_static.INCOMPLETE")) -- static_ref columns are unreliable until scan-apps is re-run with a role that can read env vars" >&2
  [ -s "$ipsf" ] || echo "merge: note -- $ipsf absent; idle static-ref targets given only as an IP won't resolve to a service (shown as '?')"

  # US = unit separator (0x1f): a NON-whitespace field delimiter. We extract only the columns we
  # need with awk (which preserves EMPTY fields) and read them US-separated -- because plain
  # `IFS=$'\t' read` COLLAPSES consecutive tabs (tab is IFS-whitespace), so a row with adjacent
  # empty columns (e.g. blank static_ref + static_ref_target) shifts every later column left and
  # the app_guid/redis_deployment we key on end up in the wrong field.
  local SEP=' ' UNK3=$'?\t?\t?' US=$'\037'
  declare -A APP_INFO SI_INFO DEP_OF_SI IP_TO_SI STAT_REF STAT_TGT
  declare -A P_BIND P_LIVE P_PLAT P_METHB ALLKEYS APP_HAS_PAIR P_UPS
  local upsf="$fwd/fwd_ups.tsv"
  local a b c d e key app si dep plat meth s2

  # reference maps
  while IFS="$US" read -r b c d e; do [ -n "$b" ] && APP_INFO["$b"]="$c"$'\t'"$d"$'\t'"$e"; done \
    < <(awk -F'\t' 'NR>1{print $2 "\037" $3 "\037" $4 "\037" $5}' "$appf")
  # forward platform (app_base.tsv column 6, scans since 2026-10-23; an older file has 5 columns -> backward only)
  declare -A APP_PLAT; local n_fplat=0 n_fapps=0
  if [ "$(head -1 "$appf" | tr -d '\r' | awk -F'\t' '{print $6}')" = platform ]; then   # CR-tolerant (a file copied through the VDI)
    local n_fodd=0
    while IFS="$US" read -r b c; do [ -n "$b" ] || continue; n_fapps=$((n_fapps+1)); c=$(printf '%s' "$c" | tr 'A-Z' 'a-z')
      case "$c" in windows|linux) APP_PLAT["$b"]="$c"; n_fplat=$((n_fplat+1));; "?") ;; *) n_fodd=$((n_fodd+1));; esac; done \
      < <(awk -F'\t' 'NR>1{sub(/\r$/,""); print $2 "\037" $6}' "$appf")
    local odd=""; if [ "$n_fodd" != 0 ]; then odd="; $n_fodd row(s) with a value that is neither windows/linux/? (hand-edited?) -- ignored"; fi
    echo "merge: platform from the forward scan (app stack) for $n_fplat of $n_fapps apps; backward (cell) value is the fallback$odd"
  else echo "merge: app_base.tsv has no 'platform' as its 6th header field (older scan-apps, or a damaged header -- DEBUG-MERGE.md step 1) -- platform from the backward scan only (Windows apps without a live connection stay unknown)"; fi
  [ -s "$sif" ]  && while IFS="$US" read -r a b c d; do [ -n "$a" ] && SI_INFO["$a"]="$b"$'\t'"$c"$'\t'"$d"; done \
    < <(awk -F'\t' 'NR>1{print $1 "\037" $2 "\037" $3 "\037" $4}' "$sif")
  [ -s "$depf" ] && while IFS=$'\t' read -r a b;       do [ "$a" = redis_deployment ] && continue; [ -n "$b" ] && DEP_OF_SI["$b"]="$a"; done < "$depf"
  [ -s "$ipsf" ] && while IFS=$'\t' read -r a b;       do [ -z "$b" ] && continue; s2=""; [ "${#a}" -ge 36 ] && s2="${a: -36}"; [ -n "$s2" ] && IP_TO_SI["$b"]="$s2"; done < "$ipsf"
  # env-key rows of an older fwd_static.tsv: exempt names leave the key: list; none left = no static ref at all
  # (an env-var/manifest row cannot be re-judged from the file: scan-apps --only-static redoes those)
  local n_extrim=0 n_exdrop=0
  [ -s "$statf" ] && while IFS=$'\t' read -r a b c;    do [ "$a" = app_guid ] && continue; [ -n "$a" ] || continue
    if [ "$b" = env-key ] && [ "$EXEMPT_N" != 0 ]; then local kk; kk=$(_exempt_keys "${c#key:}")
      if [ -z "$kk" ]; then n_exdrop=$((n_exdrop+1)); continue; fi
      [ "$kk" != "${c#key:}" ] && n_extrim=$((n_extrim+1)); c="key:$kk"; fi
    STAT_REF["$a"]="$b"; STAT_TGT["$a"]="$c"; done < "$statf"
  [ "$EXEMPT_N" = 0 ] || echo "merge: env-exempt: $n_exdrop app(s) lost their env-key static ref (every name exempt), $n_extrim kept it with exempt names removed from key:"

  # pairs from forward binds (declared cf-bind). app_guid/si are the first two (non-empty) cols,
  # so tab-collapse can't shift them -- plain read is safe here.
  [ -s "$bindf" ] && while IFS=$'\t' read -r app si c; do
    [ "$app" = app_guid ] && continue
    [ -n "$app" ] && [ -n "$si" ] && { key="$app$SEP$si"; P_BIND["$key"]=1; ALLKEYS["$key"]=1; APP_HAS_PAIR["$app"]=1; }
  done < "$bindf"

  # pairs from scan-ups (OPTIONAL): app bound to a user-provided service whose credentials point
  # at one of our redis -> a copied-credential consumer. kind=ours rows with an app and a resolved SI.
  local nups_pairs=0
  if [ -s "$upsf" ]; then
    while IFS="$US" read -r app si meth; do
      [ -z "$app" ] || [ -z "$si" ] || [ "$si" = "?" ] && continue
      key="$app$SEP$si"; P_UPS["$key"]="$meth"; ALLKEYS["$key"]=1; APP_HAS_PAIR["$app"]=1; nups_pairs=$((nups_pairs+1))
    done < <(awk -F'\t' 'NR>1 && $8=="ours" {print $1 "\037" $7 "\037" $3}' "$upsf")
  else
    echo "merge: note -- $upsf absent (scan-ups not run): UPS copied-credential consumers can only appear as live connections with method=unknown"
  fi

  # pairs from backward 06_classified (live connection). app_guid(13)/redis_deployment(12) are in
  # the MIDDLE -- extract via awk (US-separated) so blank static_ref cols can't shift them.
  # Skipped entirely in forward-only mode (DR env: no backward data).
  if [ -z "$fwd_only" ]; then
    while IFS="$US" read -r app dep plat meth; do
      { [ -z "$app" ] || [ "$app" = "?" ]; } && continue
      si=""; [ "${#dep}" -ge 36 ] && si="${dep: -36}"
      [ -z "$si" ] && continue
      key="$app$SEP$si"; P_LIVE["$key"]=1; P_PLAT["$key"]="$plat"; P_METHB["$key"]="$meth"
      ALLKEYS["$key"]=1; APP_HAS_PAIR["$app"]=1
    done < <(awk -F'\t' 'NR>1{print $13 "\037" $12 "\037" $5 "\037" $6}' "$clsf")
  fi

  local out="$base/merged_report.csv"
  echo "app_name,space,org,app_guid,method,static_ref,static_ref_target,redis_service_name,redis_service_space,redis_service_org,redis_deployment,service_instance_guid,platform,deployment_exists,live_connection,source" > "$out"

  # annotate a static target host list ("h1;h2") with the service each host resolves to:
  # an IP via the census IP map, a BOSH-DNS name via the deployment name it contains.
  # "[svc]" = one of our redis; "(this)" = the row's own redis (the usual, consistent case).
  _annot_targets(){ local list="$1" rowsi="$2" h out="" rsi n
    [ -z "$list" ] && return 0
    while IFS= read -r h; do
      [ -z "$h" ] && continue; rsi=""
      if [ -n "${IP_TO_SI[$h]:-}" ]; then rsi="${IP_TO_SI[$h]}"
      else for n in "${!DEP_OF_SI[@]}"; do [[ "$h" == *"${DEP_OF_SI[$n]}"* ]] && { rsi="$n"; break; }; done; fi
      if [ -n "$rsi" ]; then
        IFS=$'\t' read -r sname _ _ <<< "${SI_INFO[$rsi]:-$UNK3}"
        [ "$rsi" = "$rowsi" ] && h="$h [$sname (this)]" || h="$h [$sname]"
      fi
      out="${out:+$out;}$h"
    done < <(printf '%s\n' "$list" | tr ';' '\n')
    printf '%s' "$out"; }

  local aname aspace aorg sname sspace sorg depx live bound plat sref stgt method src n_pconf=0
  for key in "${!ALLKEYS[@]}"; do
    app="${key% *}"; si="${key#* }"
    IFS=$'\t' read -r aname aspace aorg <<< "${APP_INFO[$app]:-$UNK3}"
    IFS=$'\t' read -r sname sspace sorg <<< "${SI_INFO[$si]:-$UNK3}"
    dep="${DEP_OF_SI[$si]:-}"; depx="no"; [ -n "$dep" ] && depx="yes" || dep="(none)"
    live="no"; [ -n "${P_LIVE[$key]:-}" ] && live="yes"
    bound="no"; [ -n "${P_BIND[$key]:-}" ] && bound="yes"
    plat="${P_PLAT[$key]:-}"
    if [ -n "${APP_PLAT[$app]:-}" ]; then   # forward (the app's stack) wins; a disagreeing backward value is counted, not silently dropped
      [ -n "$plat" ] && [ "$plat" != "${APP_PLAT[$app]}" ] && n_pconf=$((n_pconf+1))
      plat="${APP_PLAT[$app]}"; fi
    sref="${STAT_REF[$app]:-}"; stgt="$(_annot_targets "${STAT_TGT[$app]:-}" "$si")"
    # a UPS pointing at this redis is a static reference too (frozen copy of the creds); it loses
    # to env-var/manifest only in the static_ref label -- the target column names the UPS.
    if [ -n "${P_UPS[$key]:-}" ] && [ -z "$sref" ]; then sref="ups"; stgt="${P_UPS[$key]}"; fi
    if [ "$bound" = yes ]; then method="cf-bind"
    elif [ -n "$sref" ]; then method="static-ref: $sref"
    elif [ -n "${P_METHB[$key]:-}" ]; then method="${P_METHB[$key]}"
    else method="unknown"; fi
    if [ "$bound" = yes ] && [ "$live" = yes ]; then src="both"
    elif [ "$bound" = yes ] || { [ "$live" = no ] && [ -n "${P_UPS[$key]:-}" ]; }; then src="forward"
    else src="backward"; fi
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
      "$aname" "$aspace" "$aorg" "$app" "$method" "$sref" "$stgt" "$sname" "$sspace" "$sorg" "$dep" "$si" "$plat" "$depx" "$live" "$src" >> "$out"
  done

  # pure static-ref apps: declared static, never bound, never connected (bound-but-idle's cousin)
  local pstat=0
  for app in "${!STAT_REF[@]}"; do
    [ -n "${APP_HAS_PAIR[$app]:-}" ] && continue
    IFS=$'\t' read -r aname aspace aorg <<< "${APP_INFO[$app]:-$UNK3}"
    stgt="${STAT_TGT[$app]}"; local h="${stgt%%;*}"; si="?"
    [ -n "${IP_TO_SI[$h]:-}" ] && si="${IP_TO_SI[$h]}"
    IFS=$'\t' read -r sname sspace sorg <<< "${SI_INFO[$si]:-$UNK3}"
    dep="${DEP_OF_SI[$si]:-}"; depx="no"; [ -n "$dep" ] && depx="yes" || dep="(none)"
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
      "$aname" "$aspace" "$aorg" "$app" "static-ref: ${STAT_REF[$app]}" "${STAT_REF[$app]}" "$stgt" "$sname" "$sspace" "$sorg" "$dep" "$si" "${APP_PLAT[$app]:-}" "$depx" "no" "forward" >> "$out"
    pstat=$((pstat+1))
  done
  [ "$n_pconf" = 0 ] || echo "merge: WARNING -- $n_pconf row(s) where the app's stack (forward) and the cell type (backward) disagree on platform; the stack was kept -- check those apps' cells (cellmap) before trusting either"

  local nrows; nrows=$(($(wc -l < "$out") - 1))
  echo "merge: $nrows app<->redis row(s) -> $out"
  echo "merge: (${#ALLKEYS[@]} bound/connected pair(s) + $pstat declared-static-only app(s); $nups_pairs via a user-provided service)"
  [ -s "$upsf" ] && { local nx; nx=$(awk -F'\t' 'NR>1 && $8=="external"' "$upsf" | cut -f2 | sort -u | wc -l | tr -d ' '); [ "$nx" -gt 0 ] && echo "merge: note -- $nx user-provided service(s) carry redis creds that are NOT one of ours (external redis) -> see $upsf kind=external"; }
  return 0   # the line above is false without fwd_ups.tsv (no scan-ups run) AND with one that lists no external UPS; before this it was merge's exit status -- a successful merge exited 1 unless an external UPS existed (found 2026-10-23)
}

# _census_one <dep> <outfile>: census ONE redis deployment into its OWN file (parallel-safe;
# no shared-file append, so many run concurrently). Emits rows WITHOUT a header:
#   env\tredis_dep\tredis_ip\tredis_port\tpeer_ip\tpeer_port
# Always returns 0 (soft-fail): prints a one-line reason and leaves outfile empty on any error,
# so one bad redis never aborts the batch.
_census_one(){
  local dep="$1" outfile="$2"
  local slug; slug=$(dep_slug "$dep")
  # orphaned redis (index entry but no BOSH deployment/VM) -> skip gracefully, don't abort a run
  [ -z "$slug" ] && { echo "census: $dep has no instances (orphaned / no deployment) - skipping"; return 0; }
  g_dir -d "$dep" scp "$SELF" "$slug":/tmp/rcd.sh >/dev/null 2>&1 || { echo "census: scp to $slug failed (VM down?) - skipping"; return 0; }
  # tr -d '\r': bosh ssh returns CRLF; strip it so it never enters the data (else IP keys carry \r)
  # </dev/null: bosh ssh reads stdin; without this it eats the caller's loop input
  local raw; raw=$(g_dir -d "$dep" ssh -c 'sudo bash /tmp/rcd.sh _worker-census' </dev/null 2>/dev/null | tr -d '\r')

  # distinguish worker-ran-but-empty from ssh/worker failure via the sentinel
  if ! printf '%s' "$raw" | grep -q '#RCD-DONE#'; then
    local hint; hint=$(printf '%s' "$raw" | grep -vE '^\s*$' | head -1)
    echo "census: $dep -> worker did not complete (ssh/timeout/perm) - skipping${hint:+  [$hint]}"
    return 0
  fi

  local n=0 rip rport pip pport
  while IFS=$'\t' read -r rip rport pip pport; do
    [ -z "$rip" ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ENV" "$dep" "$rip" "$rport" "$pip" "$pport" >> "$outfile"
    n=$((n+1))
  done < <(printf '%s\n' "$raw" | grep -oE '#RCD#.*' | cut -f2-)
  # this redis VM's IP(s) -> dep, so an idle redis (0 connections) still maps ip->deployment
  local _ip
  while IFS= read -r _ip; do
    [ -z "$_ip" ] && continue
    printf '%s\t%s\n' "$dep" "$_ip" >> "${outfile}.ipmap"
  done < <(printf '%s\n' "$raw" | grep -oE '#RCDIP#.*' | cut -f2-)
  echo "census: $dep -> $n live connection(s)"
}

# census: list live client connections to ONE redis deployment -> appends to $OUT/02_conns.tsv
# (single-deployment subcommand; the parallel batch in cmd_run calls _census_one directly.)
cmd_census(){
  [ -z "$REDIS_DEP" ] && die "census requires --redis <dep>"
  local f="$OUT/02_conns.tsv"
  [ -s "$f" ] || printf 'env\tredis_dep\tredis_ip\tredis_port\tpeer_ip\tpeer_port\n' > "$f"
  local tmp="$OUT/.census-single.$$.tmp"; : > "$tmp"
  _census_one "$REDIS_DEP" "$tmp"
  cat "$tmp" >> "$f" 2>/dev/null; rm -f "$tmp"
  if [ -f "${tmp}.ipmap" ]; then
    cat "${tmp}.ipmap" >> "$OUT/redis_ips.tsv"; sort -u "$OUT/redis_ips.tsv" -o "$OUT/redis_ips.tsv"; rm -f "${tmp}.ipmap"
  fi
  return 0
}

# _sweep_one: sweep a SINGLE cell in the background. Writes its rows to its own temp
# file (no lock needed -- one file per cell). scp+ssh are the slow part, so many of
# these run concurrently (bounded by RCD_PAR). Linux-only cell: Windows cells are
# filtered out by the caller (they have no bash/nsenter and only error out).
_sweep_one(){
  local cip="$1" cslug="$2" redis_ips="$3" outfile="$4"
  g_cf scp "$SELF" "$cslug":/tmp/rcd.sh >/dev/null 2>&1 || { echo "sweep: scp to $cslug failed"; return 0; }
  local dbg=""; [ -n "${RCD_DEBUG:-}" ] && dbg="DEBUG"
  local raw; raw=$(g_cf ssh "$cslug" -c "sudo bash /tmp/rcd.sh _worker-sweep $dbg $redis_ips" </dev/null 2>/dev/null | tr -d '\r')
  [ -n "${RCD_DEBUG:-}" ] && printf '%s\n' "$raw" | grep -oE '#DBG#.*'
  local n=0 ccip guid rip
  while IFS=$'\t' read -r ccip guid rip; do
    [ -z "$ccip" ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ENV" "$cip" "$cslug" "$ccip" "$guid" "$rip" >> "$outfile"
    n=$((n+1))
  done < <(printf '%s\n' "$raw" | grep -oE '#RCD#.*' | cut -f2-)
  echo "sweep: cell $cip ($cslug) -> $n container(s)"
}

# _wsweep_one: WINDOWS cell equivalent of _sweep_one. Windows containers source-NAT through
# winc-nat, so we scp windows-wsweep.ps1 and read the WinNAT session table (Get-NetNatSession):
# InternalSourceAddress = the container IP. Emits the SAME #RCD# rows (container_ip, NOGUID,
# redis_ip) -> same cellmap -> resolve joins via instance_address, exactly like linux.
_wsweep_one(){
  local cip="$1" cslug="$2" redis_ips="$3" winworker="$4" outfile="$5"
  g_cf scp "$winworker" "$cslug":C:/Windows/Temp/rcd-wsweep.ps1 >/dev/null 2>&1 || { echo "wsweep: scp to $cslug failed"; return 0; }
  # tr -d '\000\r': powershell output over bosh ssh carries NUL bytes (UTF-16-ish) + CRLF; strip
  # both so the $() capture is clean and bash doesn't warn "ignored null byte in input".
  local raw; raw=$(g_cf ssh "$cslug" -c "powershell -ExecutionPolicy Bypass -File C:/Windows/Temp/rcd-wsweep.ps1 $redis_ips" </dev/null 2>/dev/null | tr -d '\000\r')
  local n=0 tag ccip rip
  # IP-anchored parse: pull '#RCD# <container_ip> <redis_ip>' regardless of tab/space, bosh-ssh
  # line decoration, or records concatenated onto one line. instance_guid is always NOGUID on
  # windows (we join by (cell,container_ip), not CF_INSTANCE_GUID).
  while read -r tag ccip rip; do
    [ -z "$ccip" ] && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ENV" "$cip" "$cslug" "$ccip" "NOGUID" "$rip" >> "$outfile"
    n=$((n+1))
  done < <(printf '%s\n' "$raw" | grep -oE '#RCD#[[:space:]]+[0-9.]+[[:space:]]+[0-9.]+')
  echo "wsweep: windows cell $cip ($cslug) -> $n container(s)"
}

# sweep: for each cell in 02_conns.tsv, resolve its containers' connections to redis
# into (container_ip, CF_INSTANCE_GUID) -> $OUT/03_cellmap.tsv
# Cells are swept CONCURRENTLY (RCD_PAR at a time, default 8). Linux cells use the bash
# netns worker; WINDOWS cells use windows-wsweep.ps1 (WinNAT session table) IF that file is
# present next to this script -- otherwise they are skipped. The cellmap is rewritten fresh
# each run so it is safe to re-run (e.g. `reclassify`) without dupes.
cmd_sweep(){
  local conns="$OUT/02_conns.tsv"
  [ -s "$conns" ] || die "no census file at $conns; run census first"
  local redis_ips cell_ips
  redis_ips=$(awk -F'\t' 'NR>1{print $3}' "$conns" | sort -u | tr '\n' ' ')
  cell_ips=$(awk -F'\t' 'NR>1{print $5}' "$conns" | sort -u)
  if [ -z "${redis_ips// /}" ]; then
    echo "sweep: no live client connections recorded (all redis idle/orphaned, or apps not connected) - nothing to sweep"
    return 0
  fi

  local f="$OUT/03_cellmap.tsv"
  printf 'env\tcell_ip\tcell_instance\tcontainer_ip\tinstance_guid\tredis_ip\n' > "$f"

  # fetch the CF vms table ONCE, then resolve each peer IP -> instance slug offline.
  local vms; vms=$(g_cf vms 2>/dev/null)
  local par="${RCD_PAR:-8}"
  local wdir="$OUT/.sweep"; rm -rf "$wdir"; mkdir -p "$wdir"
  local winworker; winworker="$(dirname "$SELF")/windows-wsweep.ps1"     # ps1 worker for windows cells
  local cip cslug grp vline is_win cell_redis
  local launched=0 wlaunched=0 skipped_win=0 skipped_noslug=0
  for cip in $cell_ips; do
    vline=$(printf '%s\n' "$vms" | grep -E "$(ip_re "$cip")" | head -1)
    cslug=$(printf '%s' "$vline" \
      | grep -oE '[a-z][a-z0-9_-]*/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)
    [ -z "$cslug" ] && { echo "sweep: no cell instance for $cip (external/NAT?) - skipping"; skipped_noslug=$((skipped_noslug+1)); continue; }
    grp="${cslug%%/*}"
    is_win=""; case "$grp" in *[Ww][Ii][Nn][Dd][Oo][Ww][Ss]*) is_win=1 ;; esac
    if [ -n "$is_win" ] && [ ! -f "$winworker" ]; then
      echo "sweep: $cip ($cslug) windows cell but windows-wsweep.ps1 not found - skipping"; skipped_win=$((skipped_win+1)); continue
    fi
    # throttle to RCD_PAR concurrent cells
    while [ "$(jobs -rp | wc -l)" -ge "$par" ]; do sleep 0.3; done
    if [ -n "$is_win" ]; then
      # pass only THIS cell's redis IPs (census peer_ip == cell_ip) -> short arg list for cmd.exe
      cell_redis=$(awk -F'\t' -v c="$cip" 'NR>1 && $5==c{print $3}' "$conns" | sort -u | tr '\n' ' ')
      _wsweep_one "$cip" "$cslug" "$cell_redis" "$winworker" "$wdir/$cip.tsv" &
      wlaunched=$((wlaunched+1))
    else
      _sweep_one "$cip" "$cslug" "$redis_ips" "$wdir/$cip.tsv" &
      launched=$((launched+1))
    fi
  done
  wait
  cat "$wdir"/*.tsv 2>/dev/null >> "$f"
  echo "sweep: $launched linux + $wlaunched windows cell(s) swept (par=$par), $skipped_win windows skipped, $skipped_noslug unresolved"
  echo "sweep: results in $f"; column -t -s$'\t' "$f" 2>/dev/null || cat "$f"
}

# resolve: instance_guid (+ container_ip fallback) -> app name/org/space -> $OUT/05_apps.tsv
# Dumps cfdot actual-lrps ONCE from a cell (BBS is global), joins offline, then cf curl.
cmd_resolve(){
  local cm="$OUT/03_cellmap.tsv"
  [ -s "$cm" ] || die "no cellmap at $cm; run sweep first"
  command -v jq >/dev/null || die "jq required on the bastion"

  # 1) dump cfdot actual-lrps. Header-only cellmap = every peer was external/NAT -> no CF apps
  # to resolve. Emit an empty apps file and return cleanly so classify/report still run.
  local anycell; anycell=$(awk -F'\t' 'NR>1{print $3; exit}' "$cm")
  if [ -z "$anycell" ]; then
    printf 'env\tredis_ip\tcontainer_ip\tinstance_guid\tprocess_guid\tapp_guid\tapp_name\tspace\torg\tplatform\n' > "$OUT/05_apps.tsv"
    echo "resolve: no diego cells in cellmap (all external/NAT or windows) - no apps to resolve"
    return 0
  fi
  # cfdot (and bash/sudo) only exist on LINUX cells. The cellmap can list windows cells too, so
  # NEVER dump from a windows cell -- it produces garbage. BBS is global: any linux cell returns
  # every LRP, incl. windows. Prefer a linux cell from the cellmap; fall back to any linux cell.
  local cell; cell=$(awk -F'\t' 'NR>1{print $3}' "$cm" | grep -viE 'windows' | head -1)
  [ -z "$cell" ] && cell=$(g_cf vms 2>/dev/null | grep -iE 'diego|compute' | grep -viE 'windows' \
      | grep -oE '[a-z][a-z0-9_-]*/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1)
  [ -z "$cell" ] && die "no linux diego cell available for the cfdot dump (cfdot cannot run on windows)"
  echo "resolve: dumping cfdot actual-lrps from $cell (linux) ..."
  g_cf scp "$SELF" "$cell":/tmp/rcd.sh >/dev/null 2>&1 || die "scp worker to $cell failed"
  echo "--- cfdot dump diagnostics (bytes + first stderr lines) ---"
  g_cf ssh "$cell" -c 'sudo bash /tmp/rcd.sh _worker-cfdot > /tmp/rcd_lrps.json 2>/tmp/rcd_lrps.err; wc -c /tmp/rcd_lrps.json; echo --STDERR--; head -3 /tmp/rcd_lrps.err'
  echo "----------------------------------------------------------"
  g_cf scp "$cell":/tmp/rcd_lrps.json "$OUT/04_lrps.json" >/dev/null 2>&1 || die "scp cfdot dump failed"
  if [ ! -s "$OUT/04_lrps.json" ]; then
    die "cfdot dump empty. See --STDERR-- above; try the exact cfdot command you used manually and tell me its form (path/subcommand/flags)."
  fi

  # 2) normalize LRPs. cfdot carries app identity in metric_tags (app_id/app_name/space_name/
  # organization_name) -- platform-level, so it covers apps in orgs the cf user can't see and
  # needs no per-app API call. Columns: ig pg instance_address cell_id app_id app_name space org
  jq -rc '.. | objects | select(has("instance_guid") and has("process_guid"))
          | [ .instance_guid, .process_guid, (.instance_address // .address // ""), (.cell_id // ""),
              (.metric_tags.app_id // ""), (.metric_tags.app_name // ""),
              (.metric_tags.space_name // ""), (.metric_tags.organization_name // "") ] | @tsv' \
     "$OUT/04_lrps.json" > "$OUT/04_lrps.tsv" 2>/dev/null
  local lrpn; lrpn=$(wc -l < "$OUT/04_lrps.tsv" | tr -d ' ')
  echo "resolve: parsed $lrpn LRP records"
  [ "$lrpn" -eq 0 ] && die "parsed 0 LRPs; inspect $OUT/04_lrps.json (unexpected cfdot format)"

  # build lookups. instance_guid is globally unique; instance_address is unique on LINUX (silk
  # overlay) but REUSED per windows cell (winc-nat 172.30.x.x) -> key the IP map by (cell_id, ia)
  # so a windows container resolves to the app on ITS cell, not a collision on another cell.
  # META_BY_PG carries the cfdot app identity (used before falling back to cf curl).
  declare -A PG_BY_IG PG_BY_IA PG_BY_CELLIP META_BY_PG
  local ig pg ia cid m_aid m_name m_sp m_org
  while IFS=$'\t' read -r ig pg ia cid m_aid m_name m_sp m_org; do
    [ -n "$ig" ] && PG_BY_IG["$ig"]="$pg"
    [ -n "$ia" ] && PG_BY_IA["$ia"]="$pg"
    [ -n "$ia" ] && [ -n "$cid" ] && PG_BY_CELLIP["$cid $ia"]="$pg"
    [ -n "$pg" ] && META_BY_PG["$pg"]="$m_aid"$'\t'"$m_name"$'\t'"$m_sp"$'\t'"$m_org"
  done < "$OUT/04_lrps.tsv"

  # 3) walk cellmap, resolve each container to an app (cache CF API lookups)
  local out="$OUT/05_apps.tsv"
  printf 'env\tredis_ip\tcontainer_ip\tinstance_guid\tprocess_guid\tapp_guid\tapp_name\tspace\torg\tplatform\n' > "$out"
  declare -A APP_CACHE
  local e cip guid rip cinst cell_ip cid plat
  while IFS=$'\t' read -r e cell_ip cinst cip guid rip; do
    [ "$e" = env ] && continue
    [ -z "$e" ] && continue
    cid="${cinst##*/}"                            # cell_id = uuid part of the instance slug
    plat="linux"; case "$cinst" in *[Ww][Ii][Nn][Dd][Oo][Ww][Ss]*) plat="windows" ;; esac
    pg="${PG_BY_IG[$guid]:-}"                     # 1) instance_guid (linux; globally unique)
    [ -z "$pg" ] && [ -n "$cid" ] && pg="${PG_BY_CELLIP["$cid $cip"]:-}"   # 2) (cell,container_ip) -- windows-safe
    [ -z "$pg" ] && pg="${PG_BY_IA[$cip]:-}"      # 3) bare container IP (linux fallback)
    local ag name sp org meta mt_aid mt_name mt_sp mt_org
    if [ -n "$pg" ]; then
      # PRIMARY: app identity straight from cfdot metric_tags (no org-visibility gap, no API call)
      meta="${META_BY_PG[$pg]:-}"; mt_aid=""; mt_name=""; mt_sp=""; mt_org=""
      [ -n "$meta" ] && IFS=$'\t' read -r mt_aid mt_name mt_sp mt_org <<< "$meta"
      if [ -n "$mt_name" ]; then
        ag="${mt_aid:-${pg:0:36}}"; name="$mt_name"; sp="${mt_sp:-?}"; org="${mt_org:-?}"
      else
        # FALLBACK: metric_tags absent -> cf curl (cached), subject to the cf user's visibility
        ag="${pg:0:36}"
        if [ -n "${APP_CACHE[$ag]:-}" ]; then
          IFS=$'\t' read -r name sp org <<< "${APP_CACHE[$ag]}"
        else
          local aj sg
          aj=$(timeout 20 cf curl "/v3/apps/$ag" 2>/dev/null)
          name=$(printf '%s' "$aj" | jq -r '.name // "?"' 2>/dev/null)
          sg=$(printf '%s' "$aj" | jq -r '.relationships.space.data.guid // ""' 2>/dev/null)
          sp="?"; org="?"
          if [ -n "$sg" ]; then
            IFS=$'\t' read -r sp org < <(timeout 20 cf curl "/v3/spaces/$sg?include=organization" 2>/dev/null \
              | jq -r '[ (.name // "?"), (.included.organizations[0].name // "?") ] | @tsv' 2>/dev/null)
          fi
          APP_CACHE[$ag]="$name"$'\t'"$sp"$'\t'"$org"
        fi
      fi
    else
      ag="?"; name="UNRESOLVED"; sp="?"; org="?"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$e" "$rip" "$cip" "$guid" "${pg:-?}" "$ag" "$name" "$sp" "$org" "$plat" >> "$out"
  done < "$cm"

  echo "resolve: results in $out"
  column -t -s$'\t' "$out" 2>/dev/null || cat "$out"
}
# _extract_redis_hosts <blob>: emit candidate redis host/IP tokens (one per line) found in a
# CF env-vars JSON or manifest YAML blob -- values of REDIS*/VALKEY* host-ish keys, and the
# host inside redis://[user:pass@]host[:port] URLs. Best-effort; used to show WHERE a static
# reference points when it is not this row's redis.
# _redis_keys <env JSON>: the app's OWN variables (.var) whose NAME contains "redis" in any case, sorted, ;-joined.
# Names only -- never a value: REDIS_PASSWORD is a hit and its value must not reach the report. Such a variable
# means the app selects or configures its store by hand (REDIS_SERVICE=redis picks the binding by offering label:
# after the rebind the label is valkey and the lookup is empty -- ext 2026-10-25, ioredis ERR_MISSING_ARGS).
_redis_keys(){ printf '%s' "$1" | jq -r '(.var // {}) | keys[] | select(test("redis"; "i"))' 2>/dev/null | LC_ALL=C sort | paste -sd';' -; }   # C order: same on macOS and Linux
_extract_redis_hosts(){
  local blob="$1"
  printf '%s' "$blob" \
    | grep -oiE '(REDIS|VALKEY)[_A-Z0-9]*(HOST|HOSTNAME|ADDR|SERVER|NODE)"?[[:space:]]*[:=][[:space:]]*"?[^",}[:space:]]+' \
    | sed -E 's/.*[:=][[:space:]]*"?//'
  printf '%s' "$blob" \
    | grep -oiE '(redis|valkey)s?://[^",}[:space:]]+' \
    | sed -E 's#^[a-zA-Z]+://##; s#^[^@]*@##; s#[:/].*$##'
}

# classify: assign a migration method per resolved app+redis -> $OUT/06_classified.tsv
#   cf-bind    : app has a binding to THIS redis service instance (auto-migrates)
#   static-ref: env-var  : redis appears in the app's environment variables (manifest env: block
#                          or `cf set-env` -- indistinguishable, both land in the CF env store)
#   static-ref: manifest : redis appears elsewhere in the reconstructed manifest (command:,
#                          sidecars:) but NOT in env vars
#   static-ref: env-key  : no address anywhere, but the app has a variable NAMED after redis
#                          (REDIS_SERVICE, myRedisName, REDIS_PASSWORD ...): it selects or
#                          configures its store by hand; target = key:<names>, values never shown
#   unknown              : app IDENTIFIED, connects, but redis appears nowhere CF can see ->
#                          droplet config file / config-server / copied creds (app-team follow-up)
#   unresolved           : live connection seen but the APP was not identified this scan
#                          (container churned between scan steps, or CF record unreadable) ->
#                          data gap, re-run to resolve; NOT the same as unknown
# The `method` is the PRIMARY mechanism (bind wins). A separate `static_ref` column is filled
# INDEPENDENTLY (even for cf-bind apps): a bound app that ALSO hardcodes REDIS_HOST/URL will
# NOT cut over on rebind (its static creds still point at the old redis) -> migration hazard.
# So `method=cf-bind` + `static_ref=env-var` is the "looks safe but isn't" case to chase down.
# `static_ref_target` disambiguates WHICH redis the static reference points at when it is NOT
# this row's redis (env/manifest target host != this redis IP), resolved to a service name if
# that target is itself a censused redis. Blank = the static ref matches this row's redis.
cmd_classify(){
  rm -f "$OUT/.api_errors"; declare -A ENVERR
  local apps="$OUT/05_apps.tsv" conns="$OUT/02_conns.tsv"
  [ -s "$apps" ]  || die "no $apps; run resolve first"
  [ -s "$conns" ] || die "no $conns; run census first"
  command -v jq >/dev/null || die "jq required"
  exempt_note classify

  # redis_ip -> redis_dep (from census connections)
  declare -A DEP_BY_IP
  local e rd rip rport pip pport
  while IFS=$'\t' read -r e rd rip rport pip pport; do
    [ "$e" = env ] && continue
    rip=${rip//$'\r'/}; rd=${rd//$'\r'/}               # defensive: strip stray CR from older files
    [ -z "$rip" ] && continue
    DEP_BY_IP["$rip"]="$rd"
  done < "$conns"
  # supplement with the complete redis_ip->dep map (covers IDLE redis with 0 connections), so a
  # static_ref_target pointing at an idle redis still resolves to its service name.
  if [ -s "$OUT/redis_ips.tsv" ]; then
    local mdep mip
    while IFS=$'\t' read -r mdep mip; do
      mdep=${mdep//$'\r'/}; mip=${mip//$'\r'/}
      [ -z "$mip" ] && continue
      [ -z "${DEP_BY_IP[$mip]:-}" ] && DEP_BY_IP["$mip"]="$mdep"
    done < "$OUT/redis_ips.tsv"
  fi

  local out="$OUT/06_classified.tsv"
  printf 'env\tapp_name\tspace\torg\tplatform\tmethod\tstatic_ref\tstatic_ref_target\tredis_service_name\tredis_service_space\tredis_service_org\tredis_deployment\tapp_guid\tredis_ip\n' > "$out"
  declare -A SVCINFO ENVDATA MANDATA
  local cip guid pg ag name sp org platform dep si svcname svc_space svc_org method man bcount staticref in_env in_man
  local strTarget _hosts _h _div _odep _osi _osvc
  while IFS=$'\t' read -r e rip cip guid pg ag name sp org platform; do
    [ "$e" = env ] && continue; [ -z "$e" ] && continue
    rip=${rip//$'\r'/}; ag=${ag//$'\r'/}; org=${org//$'\r'/}   # defensive: strip stray CR
    [ -z "$rip" ] && continue
    dep="${DEP_BY_IP[$rip]:-?}"
    si=""; [ "${#dep}" -ge 36 ] && si="${dep: -36}"    # last 36 chars = CF service-instance GUID (empty if dep unresolved)

    # redis service instance: name + the space/org IT lives in (cached per service GUID).
    # Comparing these against the app's own space/org reveals cross-space/cross-org access
    # (an app reaching a redis managed in a different space/org).
    svcname="?"; svc_space="?"; svc_org="?"
    if [ -n "$si" ]; then
      if [ -n "${SVCINFO[$si]:-}" ]; then
        IFS=$'\t' read -r svcname svc_space svc_org <<< "${SVCINFO[$si]}"
      else
        local sj ssg
        sj=$(timeout 20 cf curl "/v3/service_instances/$si" 2>/dev/null)
        svcname=$(printf '%s' "$sj" | jq -r '.name // "?"' 2>/dev/null); [ -z "$svcname" ] && svcname="?"
        ssg=$(printf '%s' "$sj" | jq -r '.relationships.space.data.guid // ""' 2>/dev/null)
        if [ -n "$ssg" ]; then
          IFS=$'\t' read -r svc_space svc_org < <(timeout 20 cf curl "/v3/spaces/$ssg?include=organization" 2>/dev/null \
            | jq -r '[ (.name // "?"), (.included.organizations[0].name // "?") ] | @tsv' 2>/dev/null)
          [ -z "$svc_space" ] && svc_space="?"; [ -z "$svc_org" ] && svc_org="?"
        fi
        SVCINFO[$si]="$svcname"$'\t'"$svc_space"$'\t'"$svc_org"
      fi
    fi

    # unresolved: we saw a live connection but never got a usable app identity this scan
    # (container churned between scan steps, or its CF record was unreadable). This is a
    # DATA gap to re-run, NOT "redis is hidden" -- keep it distinct from unknown.
    # init BOTH unconditionally: the unresolved branch skips the static-ref block, and under
    # `set -u` the row printf must not reference an unset strTarget.
    staticref=""; strTarget=""
    if [ "$ag" = "?" ] || [ -z "$ag" ] || [ "$name" = "UNRESOLVED" ] || [ "$name" = "?" ]; then
      method="unresolved"
    else
      # binding to THIS instance? (only checkable if we resolved the service GUID)
      bcount=0
      if [ -n "$si" ]; then
        local bj; bj=$(timeout 20 cf curl "/v3/service_credential_bindings?app_guids=$ag&service_instance_guids=$si&per_page=1" 2>/dev/null)
        if printf '%s' "$bj" | jq -e '.pagination.total_results' >/dev/null 2>&1; then bcount=$(printf '%s' "$bj" | jq -r '.pagination.total_results')
        else bcount="ERR"; api_fail "bindings app=$ag si=$si" "$(api_err "$bj")"; fi     # an error is NOT "0 bindings"
      fi

      # static redis/valkey signal -- computed ALWAYS (even for cf-bind), so a bound app that
      # ALSO hardcodes redis is flagged (it won't cut over on rebind). Fetch env+manifest once
      # per app_guid and cache them; the per-redis pattern match is a cheap local grep.
      # precise signals (anchored to keep false positives low): redis IP, deployment name
      # (.bosh DNS), service GUID, a redis://|rediss://|valkey(s):// URL, or a REDIS*/VALKEY* key.
      local pat="$(ip_re "$rip")|(redis|valkey)s?://|(REDIS|VALKEY)[_A-Z0-9]*(HOST|HOSTNAME|URL|URI|ADDR|ENDPOINT|SERVER|NODE|PORT)"
      [ "$dep" != "?" ] && [ -n "$dep" ] && pat="$pat|${dep}"
      [ -n "$si" ] && pat="$pat|${si}"
      if [ -z "${ENVDATA[$ag]+x}" ]; then
        ENVDATA[$ag]=$(timeout 20 cf curl "/v3/apps/$ag/environment_variables" 2>/dev/null)
        local ee; ee=$(api_err "${ENVDATA[$ag]}"); [ -n "$ee" ] && { ENVERR[$ag]=1; api_fail "environment app=$ag" "$ee"; }
        MANDATA[$ag]=$(timeout 20 cf curl "/v3/apps/$ag/manifest" 2>/dev/null)
        ee=$(man_err "${MANDATA[$ag]}"); [ -n "$ee" ] && MANDATA[$ag]=""   # YAML endpoint: man_err, not api_err
        [ -n "${ENVERR[$ag]:-}" ] || ENVDATA[$ag]=$(_exempt_env "${ENVDATA[$ag]}")   # exempt names count for nothing
        MANDATA[$ag]=$(_exempt_man "${MANDATA[$ag]}")
      fi
      in_env=""; in_man=""; in_key=""; local _keys=""
      printf '%s' "${ENVDATA[$ag]}" | grep -qiE "$pat" 2>/dev/null && in_env=1
      printf '%s' "${MANDATA[$ag]}" | grep -qiE "$pat" 2>/dev/null && in_man=1
      [ -z "${ENVERR[$ag]:-}" ] && _keys=$(_redis_keys "${ENVDATA[$ag]}"); [ -n "$_keys" ] && in_key=1   # a variable NAMED after redis
      # env-var wins over manifest (the reconstructed manifest also contains the env: block, so
      # an env match shows up in both -- attribute it to env-var, not manifest); env-key is the
      # weakest claim (a name, no address) and only stands when neither holds an address.
      if [ -n "$in_env" ]; then staticref="env-var"; elif [ -n "$in_man" ]; then staticref="manifest"; elif [ -n "$in_key" ]; then staticref="env-key"; fi
      [ -n "${ENVERR[$ag]:-}" ] && staticref="unreadable"     # env could not be read: say so, do not imply "no static ref"

      # static_ref_target: when the app statically references a redis, find the target host it
      # points at; if that host is NOT this row's redis IP, surface it (resolved to a service
      # name when the target IP is itself a censused redis). Blank => points at THIS redis.
      strTarget=""
      if [ -n "$in_env$in_man" ]; then
        _hosts=$(_extract_redis_hosts "${ENVDATA[$ag]}"; _extract_redis_hosts "${MANDATA[$ag]}")
        _div=""
        while IFS= read -r _h; do
          _h="${_h%%[[:space:]]*}"; [ -z "$_h" ] && continue
          [ "$_h" = "$rip" ] && continue                 # matches this row's redis -> consistent
          # BOSH DNS form (<vm-uuid>.<group>.<net>.<deployment>.bosh, what a service key hands out)
          # names the deployment -> same redis as this row => consistent too
          [ -n "$dep" ] && [ "$dep" != "?" ] && [[ "$_h" == *"$dep"* ]] && continue
          _div="$_h"; break                               # first host that differs -> the target
        done <<< "$_hosts"
        if [ -n "$_div" ]; then
          _odep="${DEP_BY_IP[$_div]:-}"
          if [ -z "$_odep" ]; then                        # a DNS name naming ANOTHER censused deployment?
            local _d2; for _d2 in "${DEP_BY_IP[@]}"; do [[ "$_div" == *"$_d2"* ]] && { _odep="$_d2"; break; }; done
          fi
          if [ -n "$_odep" ]; then                        # target is itself a censused redis
            _osi=""; [ "${#_odep}" -ge 36 ] && _osi="${_odep: -36}"
            _osvc="?"
            if [ -n "$_osi" ]; then
              if [ -n "${SVCINFO[$_osi]:-}" ]; then IFS=$'\t' read -r _osvc _ _ <<< "${SVCINFO[$_osi]}"
              else _osvc=$(timeout 20 cf curl "/v3/service_instances/$_osi" 2>/dev/null | jq -r '.name // "?"' 2>/dev/null); [ -z "$_osvc" ] && _osvc="?"; fi
            fi
            strTarget="$_div [$_osvc]"
          else
            strTarget="$_div"
          fi
        fi
      elif [ "$staticref" = "env-key" ]; then strTarget="key:$_keys"   # the names, never the values
      fi

      # primary method: bind wins; else the static reference; else nothing visible -> unknown
      if [ "$bcount" = "ERR" ]; then method="api-error"         # binding lookup failed: visible, never "unknown"
      elif [ "${bcount:-0}" -gt 0 ] 2>/dev/null; then method="cf-bind"
      elif [ "$staticref" = "env-var" ];  then method="static-ref: env-var"
      elif [ "$staticref" = "manifest" ]; then method="static-ref: manifest"
      elif [ "$staticref" = "env-key" ];  then method="static-ref: env-key"
      else method="unknown"; fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$e" "$name" "$sp" "$org" "$platform" "$method" "$staticref" "$strTarget" "$svcname" "$svc_space" "$svc_org" "$dep" "$ag" "$rip" >> "$out"
  done < "$apps"

  echo "classify: results in $out"
  api_errors_check "classify" || echo "   rows affected carry method=api-error or static_ref=unreadable -- re-run reclassify after fixing access" >&2
  column -t -s$'\t' "$out" 2>/dev/null || cat "$out"
}

# report: final CSV (.txt). Dedups to one row per (app, redis). Adds EXTERNAL consumers
# (census peers whose IP is not any diego cell) as method=external.
cmd_report(){
  local cls="$OUT/06_classified.tsv" conns="$OUT/02_conns.tsv" cm="$OUT/03_cellmap.tsv"
  [ -s "$cls" ] || die "no $cls; run classify first"
  local out="$OUT/redis_consumers.txt"
  echo "app_name,space,org,platform,method,static_ref,static_ref_target,redis_service_name,redis_service_space,redis_service_org,redis_deployment" > "$out"

  # resolved rows, deduped by (app_guid,redis_deployment)
  awk -F'\t' 'NR>1 && $13!="" {
      key=$13 SUBSEP $12; if (seen[key]++) next;
      print $2","$3","$4","$5","$6","$7","$8","$9","$10","$11","$12 }' "$cls" >> "$out"

  # external consumers: census peer IPs not present as a cell in the cellmap.
  # Fill the redis service name/space/org from the classified rows (keyed by deployment)
  # so external rows still show which service -- and which space/org -- was reached.
  if [ -s "$conns" ] && [ -s "$cm" ]; then
    local cellips; cellips=$(awk -F'\t' 'NR>1{print $2}' "$cm" | sort -u)
    awk -F'\t' -v cells="$cellips" '
      BEGIN{ n=split(cells,a,"\n"); for(i=1;i<=n;i++) C[a[i]]=1 }
      FNR==NR { if (FNR>1 && $12!="") { svc[$12]=$9; ssp[$12]=$10; sorg[$12]=$11 } next }  # classified: dep -> svc info
      FNR==1 { next }                                                                      # conns header
      $5!="" && !($5 in C) {
        key=$5 SUBSEP $2; if (seen[key]++) next;
        print "EXTERNAL(" $5 "),,,,external,,," svc[$2] "," ssp[$2] "," sorg[$2] "," $2 }' "$cls" "$conns" >> "$out"
  fi

  echo "report: final CSV in $out"
  echo; cat "$out"
}

# _worker-census: RUNS ON the redis VM as root. Read-only. Emits #RCD#-tagged TSV:
#   #RCD#   <redis_ip> <redis_port> <peer_ip> <peer_port>   (one per live client connection)
#   #RCDIP# <redis_ip>                                       (this VM's own IP(s), always)
# Kernel ss (immune to rename-command hardening). Finds the real port(s) incl TLS.
# The #RCDIP# lines let the orchestrator map redis_ip->deployment even for an IDLE redis
# (0 connections), which is what lets static_ref_target resolve to a service name.
_worker_census(){
  local ports p
  ports=$(ss -Htnlp 2>/dev/null | grep -iE 'redis|valkey' | grep -oE ':[0-9]+' | tr -d ':' | sort -un)
  [ -z "$ports" ] && ports=$(grep -REhoE '^(port|tls-port) +[0-9]+' /var/vcap/jobs/*/config/* 2>/dev/null | grep -oE '[0-9]+$' | sort -un)
  for p in $ports; do
    [ "$p" = 0 ] && continue
    ss -Htn state established "sport = :$p" 2>/dev/null | awk -v p="$p" '
      NF>=2 { loc=$(NF-1); peer=$NF; li=index(loc,":"); pi=index(peer,":");
              if (li>0 && pi>0)
                printf "#RCD#\t%s\t%s\t%s\t%s\n", substr(loc,1,li-1), p, substr(peer,1,pi-1), substr(peer,pi+1) }'
  done
  # this VM's own global IPv4 address(es) -> lets idle redis still map ip->deployment
  { hostname -I 2>/dev/null | tr ' ' '\n'; ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1; } \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -vE '^127\.' | sort -u \
    | while IFS= read -r _ip; do printf '#RCDIP#\t%s\n' "$_ip"; done
  echo "#RCD-DONE#"                                   # sentinel: proves the worker actually ran
}
# _worker-sweep <redis_ip...>: RUNS ON a diego cell as root. Read-only.
# For each network namespace with an established connection to a redis IP, emits:
#   #RCD# <container_ip> <instance_guid> <redis_ip>
# instance_guid = CF_INSTANCE_GUID from a process in that netns (NOGUID if scrubbed;
# container_ip is the backup join key).
# _worker-cfdot: RUNS ON a diego cell. Emits `cfdot actual-lrps` JSON to stdout.
# Uses a LOGIN shell so the diego cfdot profile (PATH + BBS certs/env) is sourced --
# this is what makes cfdot resolvable, exactly as in an interactive bosh ssh session.
_worker_cfdot(){
  local c="${1:-cfdot}"
  if command -v "$c" >/dev/null 2>&1; then "$c" actual-lrps; return $?; fi
  bash -lc "$c actual-lrps"                          # login shell sources /etc/profile.d/*
}

_worker_sweep(){
  local dbg=""; [ "${1:-}" = DEBUG ] && { dbg=1; shift; }
  local redis_ips="$*"
  declare -A seen
  local nsfile pid ino est nl guid q qino qpid rip cip line total=0
  for nsfile in /proc/[0-9]*/ns/net; do
    pid=${nsfile#/proc/}; pid=${pid%/ns/net}
    ino=$(readlink "$nsfile" 2>/dev/null) || continue
    [ -n "${seen[$ino]:-}" ] && continue
    seen[$ino]=$pid
    total=$((total+1))
    est=$(nsenter -t "$pid" -n ss -Htn state established 2>/dev/null)
    nl=$(printf '%s\n' "$est" | grep -c . )
    # lines whose peer is a redis IP -- WHOLE-address match (ip_re), never substring:
    # 10.237.1.8 must not claim connections to 10.237.1.84 (field bug: phantom 'unknown' rows)
    local hitlines=""
    for rip in $redis_ips; do
      [ -z "$rip" ] && continue
      line=$(printf '%s\n' "$est" | grep -E "$(ip_re "$rip")")
      [ -n "$line" ] && hitlines="$hitlines$line"$'\n'
    done
    local hc; hc=$(printf '%s' "$hitlines" | grep -c . )
    [ -n "$dbg" ] && printf '#DBG#\tns=%s\tpid=%s\test=%s\tredis_hits=%s\n' "$ino" "$pid" "$nl" "$hc"
    [ "$hc" -eq 0 ] && continue
    # this netns talks to redis -> capture the app's instance guid
    guid=$(tr '\0' '\n' < /proc/$pid/environ 2>/dev/null | sed -n 's/^CF_INSTANCE_GUID=//p' | head -1)
    if [ -z "$guid" ]; then
      for q in /proc/[0-9]*/ns/net; do
        qino=$(readlink "$q" 2>/dev/null) || continue
        [ "$qino" = "$ino" ] || continue
        qpid=${q#/proc/}; qpid=${qpid%/ns/net}
        guid=$(tr '\0' '\n' < /proc/$qpid/environ 2>/dev/null | sed -n 's/^CF_INSTANCE_GUID=//p' | head -1)
        [ -n "$guid" ] && break
      done
    fi
    # emit one row per (container_ip, redis_ip); container_ip = the IP on the line that isn't redis
    printf '%s\n' "$hitlines" | grep -c . >/dev/null
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      for rip in $redis_ips; do
        [ -z "$rip" ] && continue
        printf '%s\n' "$line" | grep -qE "$(ip_re "$rip")" || continue
        cip=$(printf '%s\n' "$line" | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | grep -vFx "$rip" | head -1)
        [ -n "$dbg" ] && printf '#DBG#\tMATCH ns=%s cip=%s rip=%s :: %s\n' "$ino" "${cip:-?}" "$rip" "$line"
        [ -n "$cip" ] && printf '#RCD#\t%s\t%s\t%s\n' "$cip" "${guid:-NOGUID}" "$rip"
      done
    done <<< "$hitlines" | sort -u
  done
  [ -n "$dbg" ] && printf '#DBG#\tnetns_total=%s\n' "$total"
}

# ------------------------------------------------------------------ dispatch --
case "$SUB" in
  preflight)       cmd_preflight ;;
  run)             cmd_run ;;
  reclassify)      cmd_reclassify ;;
  scan-apps)       cmd_scan_apps ;;
  scan-ups)        cmd_scan_ups ;;
  list-redis)      cmd_list_redis ;;
  ghosts)          cmd_ghosts ;;
  merge)           cmd_merge ;;
  merge-orphaned)  cmd_merge_orphaned ;;
  inventory)       cmd_inventory ;;
  census)          cmd_census ;;
  sweep)           cmd_sweep ;;
  resolve)         cmd_resolve ;;
  classify)        cmd_classify ;;
  report)          cmd_report ;;
  selftest)        cmd_selftest ;;
  _worker-census)  _worker_census "$@" ;;
  _worker-sweep)   _worker_sweep "$@" ;;
  _worker-cfdot)   _worker_cfdot "$@" ;;
  *) echo "ERROR: unknown subcommand '$SUB'"; exit 1 ;;
esac
