#!/usr/bin/env bash
# case-retry.sh -- offline cases for `scan-apps --retry-errors` (2026-12-05): step 3 redone only for the apps whose
# env/manifest read failed in the earlier scan; fwd_static.tsv = the old rows of every other app + the new rows;
# an app deleted since is "gone" (rows dropped, not unreadable); the INCOMPLETE marker goes only when nothing is
# unreadable any more. Stub rule: an EMPTY fixture file answers nothing (a timeout).
# Negative check: R1-R3 FAIL on the script before this change (the option is unknown).
# Usage: bash test/case-retry.sh [workdir]. PASS/FAIL per check; exit 1 on any FAIL.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; T="$HERE/../redis-consumer-discovery.sh"; W="${1:-$(mktemp -d)}"; mkdir -p "$W"
fails=0; pass(){ echo "PASS  $1"; }; fail(){ echo "FAIL  $1"; fails=$((fails+1)); }
check(){ if eval "$2"; then pass "$1"; else fail "$1 -- [$2]"; fi; }
srow(){ awk -F'\t' -v g="$2" 'NR>1 && $1==g {print $2"|"$3}' "$1"; }
rows(){ awk -F'\t' 'NR>1 && $1!=""' "$1" | wc -l | tr -d ' '; }

export CFSTUB_DIR="$W/stub"; mkdir -p "$CFSTUB_DIR" "$W/a"
printf '{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"org-1","name":"sim"}]}\n' > "$CFSTUB_DIR/_v3_organizations_per_page_200.json"
printf '{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"sp-1","name":"dev","relationships":{"organization":{"data":{"guid":"org-1"}}}}]}\n' > "$CFSTUB_DIR/_v3_spaces_per_page_200.json"
apps='r-ok r-slow r-none r-manslow r-gone'
{ printf '{"pagination":{"total_results":5,"next":null},"resources":['; sep=""
  for a in $apps; do printf '%s{"guid":"%s","name":"%s-app","relationships":{"space":{"data":{"guid":"sp-1"}}},"lifecycle":{"type":"buildpack","data":{"buildpacks":[],"stack":"cflinuxfs4"}}}' "$sep" "$a" "$a"; sep=","; done
  printf ']}\n'; } > "$CFSTUB_DIR/_v3_apps_per_page_200.json"
printf '{"pagination":{"total_results":5,"next":null},"resources":[]}\n' > "$CFSTUB_DIR/_v3_apps_per_page_1.json"
printf '{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"off-1","name":"redis"}]}\n' > "$CFSTUB_DIR/_v3_service_offerings_names_redis_per_page_200.json"
printf '{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"plan-1","name":"small"}]}\n' > "$CFSTUB_DIR/_v3_service_plans_service_offering_guids_off_1_per_page_200.json"
ev(){ printf '%s\n' "$2" > "$CFSTUB_DIR/_v3_apps_${1//-/_}_environment_variables.json"; }
man(){ printf -- '---\napplications:\n- name: %s-app\n  memory: 256M\n' "$1" > "$CFSTUB_DIR/_v3_apps_${1//-/_}_manifest.yml"; }
ev r-ok   '{"var":{"REDIS_HOST":"10.1.1.1"}}';  man r-ok
: > "$CFSTUB_DIR/_v3_apps_r_slow_environment_variables.json"; man r-slow              # env: timeout
ev r-none '{"var":{"PLAIN":"1"}}'; man r-none
ev r-manslow '{"var":{"PLAIN":"1"}}'; : > "$CFSTUB_DIR/_v3_apps_r_manslow_manifest.yml"   # manifest: timeout, env fine
: > "$CFSTUB_DIR/_v3_apps_r_gone_environment_variables.json"; man r-gone               # env: timeout (and deleted before the retry)
run(){ PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/a" "$@"; }
mkdir -p "$W/a/forward"; printf 'redis_deployment\tservice_instance_guid\n' > "$W/a/forward/redis_deployments.tsv"   # what list-redis would write (merge needs it)
S="$W/a/forward/fwd_static.tsv"; F="$W/a/forward"

echo "== R0: the first scan is INCOMPLETE (two env timeouts), one manifest note"
run > "$W/scan1.log" 2>&1; rc=$?
check "R0a exit 3, marker '2 app(s) of 5', .env_errors has r-slow and r-gone, .man_errors has r-manslow, r-ok has its row" \
  "[ $rc = 3 ] && grep -q '^2 app(s) of 5: environment unreadable' $F/fwd_static.INCOMPLETE && [ \"\$(cut -f1 $F/.env_errors | sort | paste -sd, -)\" = r-gone,r-slow ] && [ \"\$(cut -f1 $F/.man_errors)\" = r-manslow ] && [ \"\$(srow $S r-ok)\" = 'env-var|10.1.1.1' ] && [ \$(rows $S) = 1 ]"
PATH="$HERE:$PATH" bash "$T" merge sbx --path "$W/a" > "$W/merge1.log" 2>&1
check "R0b merge sees the INCOMPLETE marker" "grep -q 'INCOMPLETE' $W/merge1.log"

echo "== R1: the retry: r-slow answers now, r-manslow's manifest too, r-gone is deleted (404)"
ev r-slow '{"var":{"REDIS_URL":"redis://10.2.2.2:6379"}}'; man r-manslow
printf '{"errors":[{"detail":"App not found","title":"CF-ResourceNotFound","code":10010}]}\n' > "$CFSTUB_DIR/_v3_apps_r_gone_environment_variables.json"
: > "$CFSTUB_DIR/_v3_apps_r_ok_environment_variables.json"     # r-ok would time out NOW: it must not be read again
run --retry-errors > "$W/scan2.log" 2>&1; rc=$?
check "R1a exit 0, 3 app(s) retried (r-slow r-manslow r-gone), steps 1-2 kept (no org/space lines)" "[ $rc = 0 ] && grep -q 'step 3 redone for the 3 app(s)' $W/scan2.log && ! grep -q 'scan-apps: 1 org(s)' $W/scan2.log"
check "R1b fwd_static.tsv = r-ok's OLD row kept (not re-read) + r-slow's NEW row; 2 rows" "[ \"\$(srow $S r-ok)\" = 'env-var|10.1.1.1' ] && [ \"\$(srow $S r-slow)\" = 'env-var|10.2.2.2' ] && [ \$(rows $S) = 2 ]"
check "R1c marker gone, .env_errors empty/absent, r-gone listed as gone, the earlier lists kept as .before-retry" \
  "[ ! -e $F/fwd_static.INCOMPLETE ] && [ ! -s $F/.env_errors ] && grep -q '^r-gone' $F/.env_gone && [ \"\$(cut -f1 $F/.env_errors.before-retry | sort | paste -sd, -)\" = r-gone,r-slow ] && [ \"\$(cut -f1 $F/.man_errors.before-retry)\" = r-manslow ]"
check "R1d the summary line: 3 retried, 1 gone, 2 read now; the count line still names the full scan's denominator" "grep -q 'scan-apps --retry-errors: 3 app(s) retried, 1 gone since the scan' $W/scan2.log && grep -q '2 read now' $W/scan2.log"
PATH="$HERE:$PATH" bash "$T" merge sbx --path "$W/a" > "$W/merge2.log" 2>&1
check "R1e merge no longer sees INCOMPLETE" "! grep -q 'INCOMPLETE' $W/merge2.log"

echo "== R2: nothing left to retry; the option is refused elsewhere and together with --only-static"
run --retry-errors > "$W/scan3.log" 2>&1; rc=$?
check "R2a a second retry says nothing to retry, exit 0, files untouched" "[ $rc = 0 ] && grep -q 'nothing to retry' $W/scan3.log && [ \$(rows $S) = 2 ]"
PATH="$HERE:$PATH" bash "$T" merge sbx --path "$W/a" --retry-errors > "$W/r2b.log" 2>&1; rc=$?
check "R2b --retry-errors on merge is refused" "[ $rc = 1 ] && grep -q 'scan-apps option' $W/r2b.log"
run --retry-errors --only-static > "$W/r2c.log" 2>&1; rc=$?
check "R2c --retry-errors with --only-static is refused" "[ $rc = 1 ] && grep -q 'one at a time' $W/r2c.log"

echo "== R3: a retry that fails again keeps the marker and every other row"
mkdir -p "$W/b"; cp -r "$W/a/." "$W/b/"
printf 'r-slow\tempty response (timeout / not logged in?)\n' > "$W/b/forward/.env_errors"; : > "$CFSTUB_DIR/_v3_apps_r_slow_environment_variables.json"
PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/b" --retry-errors > "$W/scan4.log" 2>&1; rc=$?
check "R3 exit 3, marker '1 app(s) of 5', r-slow still in .env_errors, r-ok's row kept, r-slow's old row dropped (it is being re-judged)" \
  "[ $rc = 3 ] && grep -q '^1 app(s) of 5: environment unreadable' $W/b/forward/fwd_static.INCOMPLETE && [ \"\$(cut -f1 $W/b/forward/.env_errors)\" = r-slow ] && [ \"\$(srow $W/b/forward/fwd_static.tsv r-ok)\" = 'env-var|10.1.1.1' ] && [ \$(rows $W/b/forward/fwd_static.tsv) = 1 ]"

echo "== R4: preconditions"
mkdir -p "$W/c"; PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/c" --retry-errors > "$W/r4.log" 2>&1; rc=$?
check "R4 no earlier scan -> refused, nothing written" "[ $rc = 1 ] && grep -q 'needs app_base.tsv' $W/r4.log && [ ! -e $W/c/forward/fwd_static.tsv ]"

echo; echo "case-retry: $fails failure(s)"; [ "$fails" = 0 ]
