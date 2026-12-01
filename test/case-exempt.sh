#!/usr/bin/env bash
# case-exempt.sh -- offline cases for env-exempt.txt (2026-11-30): names listed there count for nothing in the
# static-ref checks -- not as a redis-named key (env-key), not through the host pattern (REDIS_PORT -> env-var),
# not in the manifest's env: block -- while every other *redis* name still counts. Readers: scan-apps step 3
# (with and without --only-static) and merge over an OLDER fwd_static.tsv (key: targets trimmed/dropped).
# Negative check: cases E1/E3/E5 and X1 FAIL on the script before this change (the names were hits).
# Usage: bash test/case-exempt.sh [workdir]. PASS/FAIL per check; exit 1 on any FAIL.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; T="$HERE/../redis-consumer-discovery.sh"; W="${1:-$(mktemp -d)}"; mkdir -p "$W"
fails=0; pass(){ echo "PASS  $1"; }; fail(){ echo "FAIL  $1"; fails=$((fails+1)); }
check(){ if eval "$2"; then pass "$1"; else fail "$1 -- [$2]"; fi; }
srow(){ awk -F'\t' -v g="$2" 'NR>1 && $1==g {print $2"|"$3}' "$1"; }
col(){ awk -F, -v g="$2" -v c="$3" 'NR>1 && $4==g {print $c}' "$1" | sort -u | paste -sd, -; }

export CFSTUB_DIR="$W/stub"; mkdir -p "$CFSTUB_DIR" "$W/a"
cat > "$CFSTUB_DIR/_v3_organizations_per_page_200.json" <<'EOF2'
{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"org-1","name":"sim"}]}
EOF2
cat > "$CFSTUB_DIR/_v3_spaces_per_page_200.json" <<'EOF2'
{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"sp-1","name":"dev","relationships":{"organization":{"data":{"guid":"org-1"}}}}]}
EOF2
apps='x-only x-mix x-port x-porthost x-man x-prefix x-case'
{ printf '{"pagination":{"total_results":7,"next":null},"resources":['; sep=""
  for a in $apps; do printf '%s{"guid":"%s","name":"%s-app","relationships":{"space":{"data":{"guid":"sp-1"}}},"lifecycle":{"type":"buildpack","data":{"buildpacks":[],"stack":"cflinuxfs4"}}}' "$sep" "$a" "$a"; sep=","; done
  printf ']}\n'; } > "$CFSTUB_DIR/_v3_apps_per_page_200.json"
printf '{"pagination":{"total_results":7,"next":null},"resources":[]}\n' > "$CFSTUB_DIR/_v3_apps_per_page_1.json"
cat > "$CFSTUB_DIR/_v3_service_offerings_names_redis_per_page_200.json" <<'EOF2'
{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"off-1","name":"redis"}]}
EOF2
cat > "$CFSTUB_DIR/_v3_service_plans_service_offering_guids_off_1_per_page_200.json" <<'EOF2'
{"pagination":{"total_results":1,"next":null},"resources":[{"guid":"plan-1","name":"small"}]}
EOF2
ev(){ printf '%s\n' "$2" > "$CFSTUB_DIR/_v3_apps_${1//-/_}_environment_variables.json"; }
ev x-only     '{"var":{"REDIS_CACHE_TTL":"30","REDIS_CACHE_ENABLED":"true","REDIS_CACHETIME_IN_MIN":"5","LOG_LEVEL":"info"}}'
ev x-mix      '{"var":{"REDIS_CACHE_TTL":"30","REDIS_SERVICE":"redis"}}'
ev x-port     '{"var":{"REDIS_PORT":"6379"}}'
ev x-porthost '{"var":{"REDIS_PORT":"6379","REDIS_HOST":"10.8.8.8"}}'
ev x-man      '{"var":{"PLAIN":"1"}}'
ev x-prefix   '{"var":{"REDIS_CACHE_X":"1","REDIS_CACHE_Y":"2","REDIS_NAME":"cache-one"}}'
ev x-case     '{"var":{"redis_cache_ttl":"30"}}'
for a in $apps; do printf -- '---\napplications:\n- name: %s-app\n  memory: 256M\n' "$a" > "$CFSTUB_DIR/_v3_apps_${a//-/_}_manifest.yml"; done
# x-man: the env is clean, the manifest's env: block carries REDIS_PORT (what the reconstructed manifest shows)
printf -- '---\napplications:\n- name: x-man-app\n  memory: 256M\n  env:\n    REDIS_PORT: "6379"\n    LOG_LEVEL: info\n' > "$CFSTUB_DIR/_v3_apps_x_man_manifest.yml"

# the list, written the way a Windows editor writes it (CRLF, a comment, blank lines, mixed case)
printf '# client list\r\nREDIS_CACHETIME_IN_MIN\r\nredis_cache_enabled\r\n\r\nREDIS_CACHE_TTL   # ttl\r\nREDIS_PORT\r\n' > "$W/exempt.txt"

echo "== E: scan-apps step 3 with the list"
RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/a" > "$W/a/scan.log" 2>&1; rc=$?
S="$W/a/forward/fwd_static.tsv"
check "E0 scan-apps ran (exit 0) and said what is exempt, once, lower-cased and sorted" "[ $rc = 0 ] && grep -q 'scan-apps: env-exempt: 4 name(s) from .*exempt.txt count for nothing: redis_cache_enabled;redis_cache_ttl;redis_cachetime_in_min;redis_port' $W/a/scan.log && [ \$(grep -c 'env-exempt:' $W/a/scan.log) = 1 ]"
check "E1 only exempt names -> no static ref at all" "[ -z \"\$(srow $S x-only)\" ]"
check "E2 exempt name + REDIS_SERVICE -> env-key, key: lists REDIS_SERVICE only" "[ \"\$(srow $S x-mix)\" = 'env-key|key:REDIS_SERVICE' ]"
check "E3 REDIS_PORT alone (env-var through the host pattern before) -> no static ref" "[ -z \"\$(srow $S x-port)\" ]"
check "E4 REDIS_PORT + REDIS_HOST -> still env-var with the host (an exemption never hides another name)" "[ \"\$(srow $S x-porthost)\" = 'env-var|10.8.8.8' ]"
check "E5 REDIS_PORT only in the manifest env: block -> no static ref" "[ -z \"\$(srow $S x-man)\" ]"
check "E6 a prefix list is not in use here: REDIS_CACHE_X/Y still count (env-key with REDIS_NAME)" "[ \"\$(srow $S x-prefix)\" = 'env-key|key:REDIS_CACHE_X;REDIS_CACHE_Y;REDIS_NAME' ]"
check "E7 the match is case-insensitive (redis_cache_ttl)" "[ -z \"\$(srow $S x-case)\" ]"
check "E8 count line: 3 static refs of 7; the applied list is left beside the artifacts" "grep -q 'checked 7 app(s) for static refs (par=8), 3 with a static redis ref' $W/a/scan.log && [ \$(wc -l < $W/a/forward/env-exempt.applied | tr -d ' ') = 4 ]"

echo "== P: a PREFIX* entry"
printf 'REDIS_CACHE_*\n' > "$W/prefix.txt"; mkdir -p "$W/p"
RCD_ENV_EXEMPT="$W/prefix.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/p" > "$W/p/scan.log" 2>&1; rc=$?
S2="$W/p/forward/fwd_static.tsv"
check "P1 REDIS_CACHE_* removes X and Y, REDIS_NAME still counts" "[ $rc = 0 ] && [ \"\$(srow $S2 x-prefix)\" = 'env-key|key:REDIS_NAME' ]"
check "P2 the prefix also covers REDIS_CACHE_TTL/ENABLED but not REDIS_CACHETIME_IN_MIN (no underscore after CACHE)" "[ \"\$(srow $S2 x-only)\" = 'env-key|key:REDIS_CACHETIME_IN_MIN' ]"
check "P3 REDIS_PORT is not exempt in this list -> env-var (host pattern), empty target" "[ \"\$(srow $S2 x-port)\" = 'env-var|' ]"

echo "== N: no list / off / bad list"
mkdir -p "$W/n"; RCD_ENV_EXEMPT=none PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/n" > "$W/n/scan.log" 2>&1; rc=$?
S3="$W/n/forward/fwd_static.tsv"
check "N1 RCD_ENV_EXEMPT=none: every name counts again (x-only env-key with the three names; x-port env-var) and the run says so" "[ $rc = 0 ] && [ \"\$(srow $S3 x-only)\" = 'env-key|key:REDIS_CACHETIME_IN_MIN;REDIS_CACHE_ENABLED;REDIS_CACHE_TTL' ] && [ \"\$(srow $S3 x-port)\" = 'env-var|' ] && grep -q 'env-exempt: no list' $W/n/scan.log && [ ! -e $W/n/forward/env-exempt.applied ]"
printf 'REDIS_PORT\nREDIS CACHE\n' > "$W/bad.txt"; mkdir -p "$W/b"
RCD_ENV_EXEMPT="$W/bad.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/b" > "$W/b/scan.log" 2>&1; rc=$?
check "N2 a name with a space is refused with its line number, nothing scanned" "[ $rc = 1 ] && grep -q 'bad (line:text): 2:REDIS CACHE' $W/b/scan.log && [ ! -e $W/b/forward/fwd_static.tsv ]"
RCD_ENV_EXEMPT="$W/missing.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/b" > "$W/b/scan2.log" 2>&1; rc=$?
check "N3 RCD_ENV_EXEMPT pointing at a missing file is an error, not 'nothing exempt'" "[ $rc = 1 ] && grep -q 'no such file or empty' $W/b/scan2.log"

echo "== O: scan-apps --only-static redoes step 3 for the apps of the earlier fwd_static.tsv only"
# the N run (no list) found 7 static refs; with the list, --only-static must leave 3 and keep the previous file
RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/n" --only-static > "$W/n/only.log" 2>&1; rc=$?
check "O1 ran steps 3 only, for 7 apps, 3 static refs remain; the full scan's file kept" "[ $rc = 0 ] && grep -q 'step 3 redone for the 7 app(s)' $W/n/only.log && grep -q 'checked 7 app(s) for static refs (par=8), 3 with' $W/n/only.log && [ \$(wc -l < $W/n/forward/fwd_static.before-only-static.tsv | tr -d ' ') = 8 ]"
check "O2 the three survivors are the right ones" "[ \"\$(cut -f1 $S3 | tail -n +2 | LC_ALL=C sort | paste -sd, -)\" = 'x-mix,x-porthost,x-prefix' ]"
mkdir -p "$W/o2/forward"; RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/o2" --only-static > "$W/o2/only.log" 2>&1; rc=$?
check "O3 --only-static without an earlier scan is refused, and leaves no env-exempt.applied behind" "[ $rc != 0 ] && grep -q 'needs app_base.tsv and fwd_static.tsv' $W/o2/only.log && [ ! -e $W/o2/forward/env-exempt.applied ]"
# review 2026-11-30 finding 2: a second --only-static still starts from the FULL scan's file; a list that shrinks re-judges
printf 'REDIS_CACHETIME_IN_MIN\nREDIS_CACHE_ENABLED\nREDIS_CACHE_TTL\n' > "$W/exempt-noport.txt"
RCD_ENV_EXEMPT="$W/exempt-noport.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/n" --only-static > "$W/n/only2.log" 2>&1; rc=$?
check "O4 second --only-static with REDIS_PORT taken out: 7 apps redone again (from the kept full-scan file), x-port is env-var again" "[ $rc = 0 ] && grep -q 'step 3 redone for the 7 app(s)' $W/n/only2.log && [ \"\$(srow $S3 x-port)\" = 'env-var|' ] && [ \$(wc -l < $W/n/forward/fwd_static.before-only-static.tsv | tr -d ' ') = 8 ]"
# finding 1: an INCOMPLETE earlier scan has apps with no row to redo -> refused, marker kept
mkdir -p "$W/i/forward"; cp "$W/n/forward/app_base.tsv" "$W/n/forward/fwd_static.tsv" "$W/i/forward/"; printf '2 app(s) of 7: environment unreadable\tCF-NotAuthorized\n' > "$W/i/forward/fwd_static.INCOMPLETE"
RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/i" --only-static > "$W/i/only.log" 2>&1; rc=$?
check "O5 --only-static on an INCOMPLETE scan is refused and the marker stays" "[ $rc != 0 ] && grep -q 'earlier scan was INCOMPLETE' $W/i/only.log && [ -e $W/i/forward/fwd_static.INCOMPLETE ] && [ ! -e $W/i/forward/env-exempt.applied ]"
# finding 8: the flag belongs to scan-apps only
PATH="$HERE:$PATH" bash "$T" merge sbx --path "$W/i" --only-static > "$W/i/merge.log" 2>&1; rc=$?
check "O6 --only-static on another subcommand is refused" "[ $rc = 1 ] && grep -q 'only-static is a scan-apps option' $W/i/merge.log"

echo "== F: manifest shapes (review findings 3 and 6): folded continuation lines and quoted keys"
mkdir -p "$W/f"; export CFSTUB_DIR="$W/stubf"; mkdir -p "$CFSTUB_DIR"; cp "$W/stub"/_v3_organizations* "$W/stub"/_v3_spaces* "$W/stub"/_v3_service_* "$CFSTUB_DIR/"
fapps='f-fold f-quote f-cmd f-deep'
{ printf '{"pagination":{"total_results":4,"next":null},"resources":['; sep=""
  for a in $fapps; do printf '%s{"guid":"%s","name":"%s-app","relationships":{"space":{"data":{"guid":"sp-1"}}},"lifecycle":{"type":"buildpack","data":{"buildpacks":[],"stack":"cflinuxfs4"}}}' "$sep" "$a" "$a"; sep=","; done
  printf ']}\n'; } > "$CFSTUB_DIR/_v3_apps_per_page_200.json"
printf '{"pagination":{"total_results":4,"next":null},"resources":[]}\n' > "$CFSTUB_DIR/_v3_apps_per_page_1.json"
for a in $fapps; do ev "$a" '{"var":{"PLAIN":"1"}}'; done
# f-fold: an exempt key whose long plain value Psych folded onto deeper-indented lines, one of them a redis URL
printf -- '---\napplications:\n- name: f-fold-app\n  env:\n    REDIS_CACHE_TTL: word word word word word word word word word word word word word\n      word word redis://10.9.9.9:6379 word\n      word\n    LOG_LEVEL: info\n' > "$CFSTUB_DIR/_v3_apps_f_fold_manifest.yml"
# f-quote: the same key quoted
printf -- '---\napplications:\n- name: f-quote-app\n  env:\n    "REDIS_PORT": "6379"\n    LOG_LEVEL: info\n' > "$CFSTUB_DIR/_v3_apps_f_quote_manifest.yml"
# f-cmd: the exempt NAME used in a command line, not as a variable -> still a manifest hit (documented)
printf -- '---\napplications:\n- name: f-cmd-app\n  command: node app.js --port $REDIS_PORT\n' > "$CFSTUB_DIR/_v3_apps_f_cmd_manifest.yml"
# f-deep: the dropped key is followed by a SIBLING at the same depth that must survive (REDIS_HOST -> manifest hit;
# REDIS_SERVICE would not do: the host pattern does not match it, and env-key is read from the env only)
printf -- '---\napplications:\n- name: f-deep-app\n  env:\n    REDIS_CACHE_TTL: "30"\n    REDIS_HOST: 10.7.7.7\n' > "$CFSTUB_DIR/_v3_apps_f_deep_manifest.yml"
RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/f" > "$W/f/scan.log" 2>&1; rc=$?
S4="$W/f/forward/fwd_static.tsv"
check "F1 folded value of an exempt key is dropped with the key: no row, and the URL's host is nowhere in the output" "[ $rc = 0 ] && [ -z \"\$(srow $S4 f-fold)\" ] && ! grep -q '10.9.9.9' $S4"
check "F2 a quoted exempt key is dropped" "[ -z \"\$(srow $S4 f-quote)\" ]"
check "F3 the exempt name in a command: line still counts (manifest hit, empty target)" "[ \"\$(srow $S4 f-cmd)\" = 'manifest|' ]"
check "F4 the sibling after a dropped key survives: REDIS_HOST in the manifest env -> manifest hit with the host" "[ \"\$(srow $S4 f-deep)\" = 'manifest|10.7.7.7' ]"
export CFSTUB_DIR="$W/stub"

echo "== C: a list with comments only (finding 10)"
printf '# nothing yet\r\n\r\n' > "$W/c.txt"; mkdir -p "$W/c"
RCD_ENV_EXEMPT="$W/c.txt" PATH="$HERE:$PATH" bash "$T" scan-apps sbx --path "$W/c" > "$W/c/scan.log" 2>&1; rc=$?
check "C1 comments-only list = no names: says so naming THAT file, every name counts, no applied file" "[ $rc = 0 ] && grep -q \"env-exempt: no list ($W/c.txt absent or has no names)\" $W/c/scan.log && [ \"\$(srow $W/c/forward/fwd_static.tsv x-port)\" = 'env-var|' ] && [ ! -e $W/c/forward/env-exempt.applied ]"

echo "== X: merge over an OLDER fwd_static.tsv (scanned before the list existed)"
B="$W/m"; mkdir -p "$B/forward" "$B/backward"
SI=00000001-0000-4000-8000-000000000001
printf 'env\tapp_guid\tapp_name\tspace\torg\tplatform\n' > "$B/forward/app_base.tsv"
printf 'sbx\t%s\t%s\tdev\tsim\tlinux\n' x-only x-only-app x-mix x-mix-app x-port x-port-app >> "$B/forward/app_base.tsv"
printf 'service_instance_guid\tredis_service_name\tredis_service_space\tredis_service_org\tlast_op_type\tlast_op_state\n' > "$B/forward/fwd_redis_si.tsv"
printf '%s\tredis-one\tdev\tsim\tcreate\tsucceeded\n' $SI >> "$B/forward/fwd_redis_si.tsv"
printf 'app_guid\tservice_instance_guid\tredis_service_name\tredis_service_space\tredis_service_org\n' > "$B/forward/fwd_binds.tsv"
printf '%s\t%s\tredis-one\tdev\tsim\n' x-only $SI x-mix $SI x-port $SI >> "$B/forward/fwd_binds.tsv"
printf 'app_guid\tstatic_ref\tstatic_ref_target\n' > "$B/forward/fwd_static.tsv"
printf 'x-only\tenv-key\tkey:REDIS_CACHETIME_IN_MIN;REDIS_CACHE_ENABLED;REDIS_CACHE_TTL\nx-mix\tenv-key\tkey:REDIS_CACHE_TTL;REDIS_SERVICE\nx-port\tenv-var\t\n' >> "$B/forward/fwd_static.tsv"
printf 'redis_deployment\tservice_instance_guid\n%s\t%s\n' redis-cache-small-$SI $SI > "$B/forward/redis_deployments.tsv"
printf 'env\tapp_name\tspace\torg\tplatform\tmethod\tstatic_ref\tstatic_ref_target\tredis_service_name\tredis_service_space\tredis_service_org\tredis_deployment\tapp_guid\tredis_ip\n' > "$B/backward/06_classified.tsv"
RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" merge sbx --path "$B" > "$B/merge.log" 2>&1; rc=$?
R="$B/merged_report.csv"
check "X0 merge ok and counted: 1 dropped, 1 trimmed" "[ $rc = 0 ] && grep -q 'merge: env-exempt: 1 app(s) lost their env-key static ref (every name exempt), 1 kept it with exempt names removed from key:' $B/merge.log"
check "X1 every name exempt -> bound row with NO static ref (not a hazard any more)" "[ \"\$(col $R x-only 5)\" = cf-bind ] && [ \"\$(col $R x-only 6)\" = '' ]"
check "X2 mixed -> env-key with REDIS_SERVICE only" "[ \"\$(col $R x-mix 6)\" = env-key ] && [ \"\$(col $R x-mix 7)\" = 'key:REDIS_SERVICE' ]"
check "X3 an old env-var row stays as scanned (merge cannot re-judge it: --only-static does)" "[ \"\$(col $R x-port 6)\" = env-var ]"
check "X4 the applied list is left at the base" "[ \$(wc -l < $B/env-exempt.applied | tr -d ' ') = 4 ]"
# finding 9: a merge that stops on a missing input leaves no applied file behind
mkdir -p "$W/m2/forward"; RCD_ENV_EXEMPT="$W/exempt.txt" PATH="$HERE:$PATH" bash "$T" merge sbx --path "$W/m2" > "$W/m2/merge.log" 2>&1; rc=$?
check "X5 merge refused for missing inputs -> no env-exempt.applied" "[ $rc = 1 ] && [ ! -e $W/m2/env-exempt.applied ]"

echo; echo "case-exempt: $fails failure(s)"; [ $fails = 0 ]
