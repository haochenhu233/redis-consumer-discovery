# Debug: apps whose environment the scan could not read

For a `scan-apps` that ended with `environment UNREADABLE for N of M app(s)` and a `--retry-errors`
that left the same apps in the list. Everything here is read-only. Run it on the bastion, in the
scan's directory, with the same `cf` login the scan used.

```bash
D=<the scan directory, e.g. ./scan-2026-12-05>
cat $D/forward/.env_errors                      # one line per app: guid, error text
```

## 1. Which apps (names stay on the bastion)

```bash
awk -F'\t' 'FILENAME==ARGV[1] { g[$1]=1; next } FNR>1 && ($2 in g) { print $2, $5"/"$4, $3 }' $D/forward/.env_errors $D/forward/app_base.tsv
```

Prints guid, org/space, app name. Do the next steps once per guid.

## 2. Does the app exist, and what is it

```bash
G=<guid>
cf curl /v3/apps/$G | jq '{name, state, created_at, updated_at, lifecycle: .lifecycle.type, stack: .lifecycle.data.stack}'
```

| result | meaning | next |
|---|---|---|
| name, state and dates | the app is there | step 3 |
| `CF-ResourceNotFound` | deleted since the scan | nothing to do: `--retry-errors` drops it as gone |
| `CF-NotAuthorized` or empty | the login cannot see it | log in as an admin, run the retry again |

## 3. How long the two reads take, and how big they are

The scan gives each read 20 seconds, twice. Read with `--output`: the CLI then writes the raw body to
the file. Without it, `cf curl` prints the body through its translation templates and **panics on any
value containing `{{…}}`** ("This is a bug in cf … function "X" not defined"), printing nothing. That
was the cause on NP (2026-12-05); scans built from the bundle of 2026-12-05 (VERSION commit after `dbc6463`) read this way themselves.

```bash
time cf curl /v3/apps/$G/environment_variables --output /tmp/env-$G.json; wc -c /tmp/env-$G.json
time cf curl /v3/apps/$G/manifest --output /tmp/man-$G.yml; wc -c /tmp/man-$G.yml
grep -c '{{' /tmp/env-$G.json /tmp/man-$G.yml           # non-zero = the CLI panic was the reason
```

| result | meaning | next |
|---|---|---|
| `grep -c '{{'` is non-zero | the old scan hit the CLI panic, not the API | a scan from the new bundle, or `--retry-errors` with it |
| both answer within a few seconds | the API was slow at scan time only | `scan-apps … --retry-errors` again |
| the environment answers after more than 20 s, with a large byte count | a very large environment, the scan's timeout is too short for it | step 4, then send the time and the byte count |
| the environment answers after more than 20 s, small | Cloud Controller is slow on this app's record | step 4, then send the time; the platform team looks at the CC logs for this guid |
| nothing after a minute, or an error document | Cloud Controller cannot serve the record | send the error text; the app team's `cf env` fails the same way |

## 4. Read the environment by hand and look for Redis in it

Only needed when step 3 answered. This is what the scan would have done.

```bash
jq -r '.var | keys[]' /tmp/env-$G.json | grep -iE 'redis|valkey'                               # variables NAMED after redis
grep -oiE '(redis|valkey)s?://[^"]*|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:6379' /tmp/env-$G.json | head # addresses
grep -iE 'redis|valkey' /tmp/man-$G.yml
rm -f /tmp/env-$G.json /tmp/man-$G.yml
```

| result | meaning |
|---|---|
| nothing printed by any of the three | no static Redis reference: the app is safe to count as "no static ref" |
| a variable name only (`REDIS_SERVICE`, `REDIS_PORT` …) | the same thing the scan calls `env-key`; names in `env-exempt.txt` do not count |
| an address or a `redis://` URL | a hard-coded Redis: the app team must change it before its wave, like any `static-ref` row |

## 5. What to send back

No app, org or space names. Per guid: the step 2 state, the two `time` lines and byte counts of
step 3, and which row of the step 4 table applied. From that we either raise the scan's timeout
for the retry or ask the platform team about the Cloud Controller record.
