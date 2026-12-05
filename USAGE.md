# Redis Consumer Discovery — Usage Guide

This toolkit answers **which applications use each Redis service, and how**, ahead of the
Redis→Valkey migration. It is **read-only** — it makes no changes to any Redis, app, or
deployment, and is safe to run anytime, including production.

It works in two directions, then merges them:

| Step | Command | What it finds |
|---|---|---|
| Backward scan | `run` | who is **actually connected** to each Redis right now |
| Forward scan | `scan-apps` + `list-redis` | who is **configured** to use Redis (bindings, env vars, manifests) |
| Merge | `merge` | one combined report — **`merged_report.csv` is the deliverable** |
| Owners | `owners.sh` | adds the people to contact per app row |

The one input you must know is your **environment name** (the genesis env, e.g.
`sandbox-us-east`). A trailing `.yml` or leading `@` is fine — the script normalises it.

All commands share a **base directory** via `--path <dir>` (default: the current directory):

    <base>/backward/           <- backward scan results
    <base>/forward/            <- forward scan results
    <base>/merged_report.csv   <- the merge output (the deliverable)

---

## 1. Authenticate first

On the bastion, authenticate with Vault as you normally do, and make sure `cf` is logged in
(admin) and targeted at the foundation. The scripts use your existing genesis and `cf` sessions.

## 2. Check the environment (once per foundation)

    bash redis-consumer-discovery.sh preflight <env>
    bash redis-consumer-discovery.sh preflight <env> --redis <a-redis-deployment>

All checks should report success (`SUDO_OK`, `SCP_ROUNDTRIP_OK`, a cfdot JSON sample,
`CF_API_OK`). If any fail, resolve access before continuing.

## 3. Backward scan — who is connected

    bash redis-consumer-discovery.sh run <env> --path ./np-scan

Scans **every Redis deployment**, identifies the connected apps (Linux **and Windows** cells),
classifies each connection, and writes `./np-scan/backward/`. Skips idle/orphaned Redis
automatically; never stops on a single failure.

| Option | Effect |
|---|---|
| `RCD_PAR=<n>` | Concurrency for Redis/cells (default 8). Raise for speed, lower if the director is strained. |
| `RCD_RESUME=1` | Continue an interrupted scan; skip Redis already done. |
| `RCD_INCLUDE_VALKEY=1` | Also scan Valkey (default: Redis only). |
| `--redis <deployment>` | Scan a single Redis deployment (spot check). |

> **Windows cells:** keep `windows-wsweep.ps1` in the same directory as the main script (it
> comes with the repo). Without it, Windows cells are skipped and their apps appear as
> `external`.

> An app must have a **live connection** to be seen by this scan — that's what the forward
> scan (next) compensates for. Still, running it a few times across a business day improves
> coverage.

## 4. Forward scan — who is configured

    bash redis-consumer-discovery.sh scan-apps  <env> --path ./np-scan
    bash redis-consumer-discovery.sh list-redis <env> --path ./np-scan
    bash redis-consumer-discovery.sh scan-ups   <env> --path ./np-scan

`scan-apps` sweeps the CF API: every app (name, space, and its **stack** → `platform`), service
binding, env var, and manifest (this is the slow phase at thousands of apps; it needs a `cf` user
that can read env vars — full admin). It prints `platform from the app's stack: N windows, N linux,
N unknown (of N)` — `unknown` is a stack name that is neither `windows*` nor `cflinuxfs*`.
Variable names listed in `env-exempt.txt` next to the script are ignored by the static-ref checks
(§8); `scan-apps … --only-static` re-judges only the apps of an earlier scan after the list changed.
`list-redis` records which Redis deployments actually exist in BOSH.
`scan-ups` reads every **user-provided service**'s credentials and matches them against our
Redis (IP / deployment name / instance GUID): a UPS is a frozen copy of credentials that no
binding scan can see, and without this step such consumers only appear as live connections with
`method=unknown`. Output `forward/fwd_ups.tsv` (`kind=ours` → merge reports the bound apps as
`static-ref: ups` with the UPS name as target; `kind=external` → the UPS points at a Redis that is
not ours; blank `app_guid` → the UPS exists but nothing is bound to it). Needs a role that can
read UPS credentials (admin / SpaceDeveloper); unreadable ones are counted and fail the step.

Optional cross-check — service instances that exist in CF but have no BOSH deployment (and
vice versa):

    bash redis-consumer-discovery.sh ghosts <env> --path ./np-scan

## 5. Merge — the deliverable

    bash redis-consumer-discovery.sh merge <env> --path ./np-scan

Joins both scans into **`./np-scan/merged_report.csv`** — one row per app↔Redis relationship.

> **Environments with zero live connections** (e.g. DR foundations) merge fine: the report is
> built from the forward scan alone and every row shows `live_connection=no`. That is the
> correct statement for a DR env — configured consumers, nothing talking at scan time.

## 6. Owners — who to contact per app

    bash owners.sh ./np-scan

Appends three columns to the report → **`merged_report_owners.csv`** (original untouched):

| Column | Content |
|---|---|
| `org_managers` | human org managers (always listed) |
| `space_owners` | **space manager(s)** if the space has any; otherwise up to **5 space developers** |
| `owner_source` | `space-manager` / `space-developers` / `none` |

Only **human** users are listed (usernames that look like emails); CI/service accounts are
filtered out. `owner_source = none` means no human owner was found — contact the
`org_managers`. Owner data is fetched fresh from the CF API at run time, so contacts are
current even for an older scan. To split the report for distribution: open
`merged_report_owners.csv`, group by org+space, send each chunk to its `space_owners`.

## 7. Re-deriving without re-scanning

- `reclassify <env> --path <base>` — re-runs the backward classification from the existing
  census (no Redis re-scan). Use after script updates.
- `merge` and `owners.sh` can be re-run anytime against existing files; `owners.sh` with
  `RCD_OWNERS_OFFLINE=1` reuses its previously fetched CF data.

---

## 8. Reading `merged_report.csv`

Columns: `app_name, space, org, app_guid, method, static_ref, static_ref_target,
redis_service_name, redis_service_space, redis_service_org, redis_deployment,
service_instance_guid, platform, deployment_exists, live_connection, source`
(+ the three owner columns after `owners.sh`).

**`method`** — how the app accesses Redis, and what migration needs:

| `method` | Meaning | Migration action |
|---|---|---|
| `cf-bind` | Standard service binding. | Migrated by the platform. No app-team action. |
| `static-ref: env-var` | Redis address set in the app's env vars. | Update the env var to the new details. |
| `static-ref: manifest` | Redis address on the start command / sidecar. | Update the manifest and re-push. |
| `static-ref: env-key` | No address, but the app has an env var **named** after redis (`REDIS_SERVICE`, `myRedisName`, `REDIS_PASSWORD` …) — it picks or configures its store by hand; `static_ref_target` lists the names (`key:…`), never the values. On a bound app this also makes it a **hazard** in the plan. Names listed in `env-exempt.txt` (below the table) do not count. | App team confirms what the variable does; a label/name selector is set to the new value before the app's wave. |
| `unknown` | App identified, but its Redis config isn't visible to the platform (config file / config server). | App-team review. |
| `unresolved` | Connection seen but the app couldn't be identified in that scan. | Transient — re-run the scan. |
| `external` | A connection from outside Cloud Foundry. | Service-owner review. |

**`env-exempt.txt` — names that count for nothing.** Some variables say "redis" but neither select a
binding nor hold an address (`REDIS_CACHE_TTL`, `REDIS_CACHE_ENABLED`, `REDIS_CACHETIME_IN_MIN`,
`REDIS_PORT`); without a list every app carrying one is a hazard. The file sits next to the script
(override with `RCD_ENV_EXEMPT=<file>`; `RCD_ENV_EXEMPT=none` exempts nothing), one name per line,
`#` comments, case-insensitive, an exact name or `PREFIX*`. An exempt **variable** is removed from
the app's env and from the manifest's `env:` block (its continuation lines included) **before** any
check, so it counts neither as a name (`env-key`) nor through the host pattern (`REDIS_PORT` →
`env-var`) — every other `*redis*` name still counts, and so does the name written anywhere else
in a manifest (`command: node app.js --port $REDIS_PORT` is still a `manifest` hit: a reference the
scan cannot judge). `scan-apps`, `classify` and `merge` each print once what is exempt and leave
the list as `env-exempt.applied` beside their artifacts. Applying a new list to an **existing**
scan: `merge` alone fixes the `env-key` rows (exempt names leave `key:`; none left = no static
ref); an `env-var` row cannot be re-judged from the file, so run
`scan-apps <env> --path <dir> --only-static` first — it redoes step 3 only for the apps the full
scan found a static ref on (hundreds, not thousands; the full scan's file is kept once as
`fwd_static.before-only-static.tsv` and every later `--only-static` starts from it, so a list that
shrinks is honoured too; a scan marked INCOMPLETE is refused), then `merge` again.

**A scan marked INCOMPLETE** (`environment UNREADABLE for N of M app(s)`: the CF API answered nothing for
a few apps, twice) does not need the whole step again. `scan-apps <env> --path <dir> --retry-errors`
redoes step 3 only for the apps in `.env_errors` and `.man_errors`; `fwd_static.tsv` keeps the rows of
every other app and gets the new ones. An app deleted since the scan is reported as gone and dropped,
not counted as unreadable. The marker goes away when nothing is left unreadable; the earlier error
lists are kept as `.env_errors.before-retry` / `.man_errors.before-retry`. One known cause that looked
like a timeout: an environment value containing `{{…}}` makes the `cf` CLI itself panic when it prints
the body (its translation templates); since this build the per-app reads go through `cf curl --output`,
which never prints the body, so those apps read fine. If the same apps fail again
the API is overloaded: a smaller `RCD_PAR` and another `--retry-errors`. When every app fails the same
way, it is the role, not the API: log in as an admin and run the full `scan-apps`.
`compare-reports.sh old.csv new.csv` → `hazards-cleared.csv` lists exactly the apps the list
removed from the hazard set. `REDIS_PORT` is in the shipped list on the assumption that the Valkey
plan listens on the same port and protocol as the Redis it replaces; remove the line if a plan is
TLS-only or on another port.

**The hazard filter — check this first:** rows with `method = cf-bind` **and** `static_ref`
not empty are bound apps that *also* hardcode the address. The binding migrates, the
hardcoded copy silently doesn't — these apps need the env var removed/updated before their
migration. `static_ref_target` shows where the hardcoded copy points when it is a *different*
Redis than this row's (blank = same Redis, the normal case).

**Other columns worth knowing:**
- `live_connection` — `yes` = seen talking at scan time; `no` = configured but idle at scan.
  **Idle apps still migrate** — don't skip them.
- `deployment_exists` — `no` = the CF service instance has no BOSH deployment behind it (a
  ghost); bindings to it are dangling and need cleanup, not migration.
- `platform` — `windows` or `linux`, from the **app's stack** (forward scan, since 2026-10-23); the
  cell type of a live connection is the fallback (and the only source for scans made with an older
  `scan-apps`, where Windows apps without a live connection stayed blank). Blank = stack unknown and
  no live connection. `merge` warns when stack and cell disagree. Same migration either way, but
  the migration tool drills Windows apps separately, so the count matters.
- `source` — `both` (configured + connected), `forward` (configured only), `backward`
  (connected but no binding found).
- `space`/`org` vs `redis_service_space`/`redis_service_org` — when they differ, the app uses
  a Redis owned by another team; coordinate both sides.

**Backward-only output** (in `backward/`): `redis_consumers.txt` is the connection-only
report, and `orphaned/…tsv` lists Redis with no consumers seen in that scan. The numbered
`0*.tsv` files are working files — ignore them.

---

## 9. Notes

- Everything is **read-only**; run anytime, including business hours in production.
- A single backward scan is a snapshot — repeat runs across a business day improve coverage;
  the forward scan covers configured-but-idle apps regardless.
- **Line endings:** the scripts need Unix (LF) endings. A fresh `git clone` handles this (the
  repo's `.gitattributes` forces it). If you copied a file another way and see errors like
  `\r: command not found`, convert once: `sed -i 's/\r$//' <file>`.
