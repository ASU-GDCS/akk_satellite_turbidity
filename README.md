# akk_satellite_turbidity

Satellite-detected turbidity event outlines along the West Hawaiʻi coast for the
[Akoakoa](https://github.com/ASU-GDCS) geoportal.

On a schedule:

1. **Daily: `gee-monitor`.** Google Earth Engine compares new Landsat 8/9, Sentinel-2 and
   PlanetScope imagery with 2023 baselines, outlines likely turbidity events, and exports
   per-day vector and raster files to `gs://akoakoa-turbidity/<satellite>/<YYYY>/`.
2. **Wednesday: `ingest`.** The new vector files are collected, unioned per satellite and
   date, and filtered by size. You review them on a map, and after you approve they're
   appended to [`data/turbidity_outlines.geojson`](data/turbidity_outlines.geojson). ArcGIS
   Online (AGOL) reads that file straight from GitHub. The source files are then gzipped
   into an archive prefix in the bucket.

Both run on CircleCI. **This repository contains no credentials.** Google access is
keyless (OIDC + Workload Identity Federation). The Planet API key lives in a restricted
CircleCI context, and the optional Slack webhook URL in the CircleCI project settings.

```mermaid
flowchart LR
  subgraph Mon["Daily · gee-monitor"]
    L[landsat job] & S[sentinel2 job] & P[planet job ×2]
  end
  P -- order --> PL[(Planet)] -- delivers --> EE[(Earth Engine)]
  L & S & P -- compute --> EE
  EE -- export vector/raster --> B[(gs://akoakoa-turbidity<br/>landsat/ sentinel2/ planet/)]
  L & S & P -- per-day marker --> ST[(…/state/)]
  subgraph Wed["Wednesday · ingest"]
    PR[prepare-outlines] --> H{{hold-for-review<br/>approval}} --> PU[publish-outlines] --> AR[archive-ingested]
  end
  B -- un-archived vectors --> PR
  PU -- git push --> GJ[data/turbidity_outlines.geojson]
  GJ -- raw URL --> AGOL[ArcGIS Online]
  AR -- gzip + verify + move --> AV[(…/archive/)]
```

---

## Contents

- [How it works](#how-it-works)
- [Repository layout](#repository-layout)
- [Secrets and identities](#secrets-and-identities)
- [One-time setup](#one-time-setup)
  - [1. GitHub](#1-github)
  - [2. Google Cloud (keyless access)](#2-google-cloud-keyless-access)
  - [3. CircleCI](#3-circleci)
  - [4. ArcGIS Online](#4-arcgis-online)
  - [5. Cut over from the old systemd service](#5-cut-over-from-the-old-systemd-service)
- [Routine operation](#routine-operation)
- [Layer history](#layer-history)
- [Common tasks](#common-tasks)
- [Local development](#local-development)
- [Troubleshooting](#troubleshooting)
- [Credits](#credits)

---

## How it works

### `gee-monitor` (daily)

`akk-monitor --satellite <landsat|sentinel2|planet>` runs once per satellite as three
CircleCI jobs. A normal run has one new day per satellite. After an outage there's a backlog,
which `parallelism` spreads across machines (Planet uses 2).

- **Which days get processed.** Each satellite processes every day in
  `[max(processed_through + 1, today − lookback_days), today − lag_days]` that has no
  **state marker**. A marker is the object
  `gs://akoakoa-turbidity/state/<satellite>/<YYYY-MM-DD>.json`. It's written
  when a day finishes, including days with no imagery. A failed or timed-out day has no
  marker, so the next run retries it automatically. The lags are 8 days for Landsat,
  5 for Sentinel-2 and 1 for Planet, matching when imagery becomes available. All of
  these settings are in [`config/pipeline.toml`](config/pipeline.toml).
- **Time limits.** Days are independent, so they're split round-robin across the job's
  parallel nodes. A node stops starting new days after `time_budget_minutes` (40), which
  keeps it under CircleCI's job limit (1 h on the Free plan). Anything left over is
  picked up by the next run.
- **Planet.** For each day, Planet is searched first. If there are no scenes, the day is
  recorded as done with 0 images. The old code placed an empty order, got
  `ItemIDs is empty`, and stalled. Otherwise an order is placed and delivered straight
  into the Earth Engine collection `imagery/planet/daily_test_17May/<date>`, processed,
  and cleaned up. Delivery usually takes 15–25 min but can take an hour. The job waits up
  to 35 min, printing the order state each minute. After that the day is `deferred`. The
  order keeps running, and the next run picks up that same order instead of ordering
  the scenes again.
- **Export failures.** A failed export fails the day, and the day is retried. The old
  code printed export failures and marked the day as done anyway.

### `ingest` (Wednesdays)

1. **`prepare-outlines`**
   - Lists every `<sat>/<YYYY>/vector/<date>.geojson` that is still in
     place. Ingested files get archived, so anything still there hasn't been ingested.
   - Converts them to the published schema (`Satelite, ID, Date, PixelCount, Area_ha`)
     and unions outlines per satellite and date, using the same logic and filters as the
     original `combine_by_date.py`.
   - Appends them to a copy of the layer. A satellite/date pair already in the layer, or
     listed in [`config/exclusions.txt`](config/exclusions.txt), is never added.
   - Saves review artifacts: `summary.md`, `map.html` and `new_outlines.geojson`, plus
     `manifest.json`, the exact generation and MD5 of every source file.
2. **`hold-for-review`.** The workflow pauses until someone clicks **Approve**.
3. **`publish-outlines`** commits the candidate layer to `main` using a write deploy key.
   It refuses if the layer changed since `prepare`.
4. **`archive-ingested`** handles each file in the manifest:
   1. Downloads the reviewed generation and checks its MD5.
   2. Writes `archive/<sat>/<YYYY>/vector/<date>.geojson.gz`. It never
      overwrites an existing archive object.
   3. Reads that copy back, decompresses it and compares the MD5.
   4. Only then deletes the original, and only if it is still the same generation.

   Rasters are never touched. Re-running this job is safe.

Ingesting "whatever hasn't been archived yet" replaces the old date-window bookkeeping,
which had a bug. Landsat and Sentinel-2 outlines are exported 5–8 days after the
acquisition date. Any that arrived after an ingest, but were dated before it, were
**never collected**. For example, Sentinel-2 on 2026-02-01 and 2026-02-04 was exported
on 02-14, after the 02-05 ingest. The first ingest run offers those as **backfill**.

## Repository layout

```
.circleci/config.yml           all pipelines (selected by the `run` pipeline parameter)
ci/gcp_wif_login.sh            writes the keyless Google credential config for a job
ci/oidc_token.sh               hands google-auth a fresh CircleCI OIDC token
ci/push_layer.sh               commits the approved layer with the deploy key
ci/notify_slack.sh             posts ingest alerts to Slack
config/pipeline.toml           non-secret settings: bucket, prefixes, assets, lags, cut-over dates
config/exclusions.txt          satellite/date outlines never to publish
config/*.geojson               ROI / AOI geometries
data/turbidity_outlines.geojson  THE published layer (AGOL reads this)
src/akk_turbidity/
  monitor/                     Earth Engine processing per satellite (ported from the original repo)
  run_monitor.py               akk-monitor: day scheduling, state markers, time budget
  state.py                     per-day GCS markers
  ingest/                      akk-ingest: collect, combine, review, apply, archive
  auth.py                      credentials (Application Default Credentials) + akk-auth-check
tools/order_planet_baseline.py one-off: order Planet imagery into EE (baseline building)
tests/                         offline tests (fake GCS); run in CI on every push
```

## Secrets and identities

Nothing sensitive is committed. Every push runs [gitleaks](https://github.com/gitleaks/gitleaks)
over the full history, using the default rules plus rules for Planet keys and
base64/JSON service-account keys; see [`.gitleaks.toml`](.gitleaks.toml).

Everything the jobs need comes from the CircleCI context **`akk-turbidity`**. Enter literal
values: CircleCI does not expand `${VAR}` inside context values.

| Variable | Secret? | What it is |
|---|---|---|
| `PLANET_API_KEY` | **yes** | Planet API key used to order daily PlanetScope scenes. |
| `GCP_WIF_PROVIDER` | no | `projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/circleci/providers/circleci-akk` |
| `CIRCLECI_OIDC_AUDIENCE` | no | Your CircleCI **organization ID**, used as the token audience. |
| `GEE_SERVICE_ACCOUNT` | no | Service account the daily `gee-monitor` jobs act as. It runs Earth Engine and writes exports and state markers. |
| `INGEST_SERVICE_ACCOUNT` | no | Service account the Wednesday jobs act as. It reads, writes and deletes objects in the bucket. |

Two more credentials are stored in the CircleCI project settings: the **GitHub deploy key**
(write access to this repository only) and, for alerts, `SLACK_WEBHOOK_URL`.

There are no Google key files anywhere. CircleCI issues each job a short-lived OIDC
token. Google STS exchanges it, and only if the token comes from **this CircleCI
project** and the **`main` branch**, for a one-hour token of the service account.

## One-time setup

You need admin on the GitHub org, owner or IAM admin on the Google Cloud projects
involved, and admin on the CircleCI org.

### 1. GitHub

1. **Create the repository**, private at first, and push:
   ```bash
   gh repo create ASU-GDCS/akk_satellite_turbidity --private --source . --push
   ```
   Switch it to public only after the whole pipeline has run end to end (step 5):
   **Settings → General → Danger Zone → Change visibility**.
2. **Secret scanning:** go to **Settings → Code security** and enable *Secret Protection*
   and *Push protection*. Both are free on public repositories.
3. **Deploy key** that CircleCI uses to push the approved layer:
   ```bash
   ssh-keygen -t ed25519 -N "" -C "circleci akk_satellite_turbidity" -f ./akk_deploy_key
   ```
   - In GitHub: **Settings → Deploy keys → Add deploy key**. Paste `akk_deploy_key.pub`
     and tick **Allow write access**.
   - In CircleCI (step 3.4), add the private `akk_deploy_key`.
   - Then delete both local files: `shred -u akk_deploy_key akk_deploy_key.pub`.
4. **Protect `main`:** go to **Settings → Rules → New branch ruleset** targeting `main`.
   Block force pushes and deletions. If you also *Require a pull request*, add
   **Deploy keys** to the ruleset's bypass list so the bot can still push.

### 2. Google Cloud (keyless access)

The identity pool lives in the Earth Engine project. You need the CircleCI **organization
ID** and **project ID** (step 3.2) first.

```bash
PROJECT_ID=akoakoa-turbidity
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')
CIRCLECI_ORG_ID=<organization id>          # CircleCI Organization Settings > Overview
CIRCLECI_PROJECT_ID=<project id>           # CircleCI Project Settings > Overview
POOL=circleci
PROVIDER=circleci-akk
GEE_SA=akoakoa-turbidity@${PROJECT_ID}.iam.gserviceaccount.com   # existing Earth Engine service account
INGEST_SA=turbidity-ingest@${PROJECT_ID}.iam.gserviceaccount.com
BUCKET=akoakoa-turbidity                                                 # bucket in this same project

gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  --project "$PROJECT_ID"

# Identity pool + CircleCI OIDC provider (only this CircleCI project, only main)
gcloud iam workload-identity-pools create "$POOL" --project "$PROJECT_ID" \
  --location global --display-name "CircleCI"
gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" --project "$PROJECT_ID" \
  --location global --workload-identity-pool "$POOL" \
  --issuer-uri "https://oidc.circleci.com/org/${CIRCLECI_ORG_ID}" \
  --allowed-audiences "${CIRCLECI_ORG_ID}" \
  --attribute-mapping "google.subject=assertion['oidc.circleci.com/project-id'],attribute.project_id=assertion['oidc.circleci.com/project-id'],attribute.vcs_ref=assertion['oidc.circleci.com/vcs-ref']" \
  --attribute-condition "assertion['oidc.circleci.com/project-id'] == '${CIRCLECI_PROJECT_ID}' && assertion['oidc.circleci.com/vcs-ref'] == 'refs/heads/main'"

MEMBER="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.project_id/${CIRCLECI_PROJECT_ID}"

# Dedicated service account for the ingest/archive jobs
gcloud iam service-accounts create turbidity-ingest --project "$PROJECT_ID" \
  --display-name "akk turbidity ingest (CircleCI)"

# Let CircleCI jobs impersonate both service accounts
for SA in "$GEE_SA" "$INGEST_SA"; do
  gcloud iam service-accounts add-iam-policy-binding "$SA" --project "$PROJECT_ID" \
    --role roles/iam.workloadIdentityUser --member "$MEMBER"
done
```

**Bucket.** Exports, state markers and archives live in `gs://akoakoa-turbidity`, a bucket
in this same project (us-central1, uniform bucket-level access, not public). It replaced
`gs://hawaii-bucket/TurbidityTest/` in project HawaiiCoralMapsProject on 2026-10-21; that
folder's contents were copied to this bucket's root. Both service accounts need object read, write, list and delete on it,
which `roles/storage.objectUser` grants. To recreate the bucket and the grants:

```bash
gcloud storage buckets create "gs://$BUCKET" --project "$PROJECT_ID" \
  --location us-central1 --uniform-bucket-level-access
for SA in "$GEE_SA" "$INGEST_SA"; do
  gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
    --member "serviceAccount:$SA" --role roles/storage.objectUser
done
```

Project owners can read and write the bucket with their own Google account, so local
read-only runs need no impersonation (see [Local development](#local-development)).

**Earth Engine:** nothing changes. The existing GEE service account is already registered and has
Earth Engine access in the project. Only the way the jobs authenticate as it changes.

### 3. CircleCI

1. **Add the project:** go to **Projects → Set Up Project → ASU-GDCS/akk_satellite_turbidity**
   and choose *use existing config* (`.circleci/config.yml`, branch `main`).
2. **Note the IDs** you need for step 2:
   - the organization ID, from **Organization Settings → Overview**;
   - the project ID, from **Project Settings → Overview**.
3. **Context:** go to **Organization Settings → Contexts → Create Context** and name it
   `akk-turbidity`.
   - Add the five variables from [Secrets and identities](#secrets-and-identities).
   - Under **Project restrictions**, allow only this project.
   - Under **Expression restrictions**, add `pipeline.git.branch == "main"`.
   - If your org offers security groups for contexts (GitHub OAuth orgs), limit the
     context to the people allowed to approve publishing. The jobs after the approval
     use this context, so in practice only those people can approve.
4. **Deploy key:** go to **Project Settings → SSH Keys → Additional SSH Keys → Add SSH Key**.
   Set the hostname to `github.com` and paste the private `akk_deploy_key` from step 1.3.
5. **Forked PRs:** go to **Project Settings → Advanced**.
   - Turn **off** *Pass secrets to builds from forked pull requests*.
   - Turn **off** *Build forked pull requests*. If you want fork PRs checked, you can
     leave it on, because the `checks` job uses no context.
   - Build logs and artifacts of a public project are public. Nothing in them is
     sensitive, and context values are masked in logs.
6. **Schedules:** go to **Project Settings → Project Setup**. On the pipeline card, click
   **Schedule +** once for each row below. Times are in UTC.

   | Name | Repeats | Time (UTC) | Branch | Pipeline parameter | Attribution |
   |---|---|---|---|---|---|
   | `gee-monitor-daily` | every day | 13:00 (03:00 HST) | `main` | `run` = `gee-monitor` | Scheduling system |
   | `ingest-weekly` | Wednesday | 18:00 (08:00 HST) | `main` | `run` = `ingest` | Scheduling system |

   For the parameter, click **Add parameter** or **Populate from config**. The name is `run`,
   the value is exactly `gee-monitor` or `ingest`, and without it the schedule would only run
   `checks`. Leave the existing push trigger in place; with no parameter it runs `checks`.
7. **Notifications:** in **User Settings → Notifications**, enable email for failed
   workflows and for workflows awaiting approval, if your plan offers it. CircleCI's
   failure emails replace the old `mail` alerts.
   - **Slack** (optional): add `SLACK_WEBHOOK_URL`, a Slack incoming webhook URL, under
     **Project Settings → Environment Variables**. The `ingest` jobs post to it when an update
     is waiting for approval or a job fails. It is a secret, so keep it out of this repository.
8. **Test access:** go to **Trigger Pipeline** on `main`, add the parameter
   `run` = `auth-check` and run it. Both steps must print `OK`.

### 4. ArcGIS Online

The layer's public URL is:

```
https://raw.githubusercontent.com/ASU-GDCS/akk_satellite_turbidity/main/data/turbidity_outlines.geojson
```

In AGOL, go to **Content → New item → URL**, paste the URL, and choose type **GeoJSON**.
Map Viewer reads the file live, so new outlines appear after the Wednesday approval.
GitHub's cache delays this by up to about 5 minutes.

If you need a *hosted* feature layer instead, for heavier symbology or queries, you have
to overwrite it from the URL after each update.

The file is about 18 MB and grows by roughly 1 MB a month. GitHub's per-file limit is
100 MB.

### 5. Cut over from the old systemd service

Do these steps in order so that no day is processed twice or skipped.

1. On phx-login02, stop the old timer:
   ```bash
   systemctl --user disable --now turbidity_monitor.timer
   ```
2. Copy the last processed dates from the old `config/app.config` (`[timestamps]`) into
   `processed_through` in `config/pipeline.toml`, then commit. Nothing on or before
   those dates is reprocessed.
3. Run `auth-check`, then trigger `run` = `gee-monitor` by hand. Check that the day
   markers appear under `state/`.
4. Trigger `run` = `ingest` by hand and review the first update.
   - It lists every vector file ever exported. Files already in the layer show as
     `duplicate` and are only archived.
   - Outlines the old process missed show as **backfill**.
   - If any of those were deliberately left out of the layer before, add them to
     `config/exclusions.txt`, commit, and re-run the ingest.
   - Then approve.
5. Point AGOL at the raw URL (step 4). The repository is already public, which the raw URL
   needs.
6. Retire the old credentials. They're no longer needed, and some were exposed:
   ```bash
   gcloud iam service-accounts keys list --iam-account "$GEE_SA"
   gcloud iam service-accounts keys delete <KEY_ID> --iam-account "$GEE_SA"   # every user-managed key
   # and the old bucket-access key that update_outlines.sh used
   ```
   Also rotate the Planet key if it was ever stored in the old repository.

## Routine operation

**Each day,** `gee-monitor` runs on its own. You only hear about it when it fails.
- The log ends with a per-day summary: `done`, `failed` or `deferred`.
- `failed` and `deferred` days are retried by the next day's run automatically.
- A day that keeps failing for longer than `lookback_days` (30) is dropped from the
  schedule. Fix it and run it by hand (see [Common tasks](#common-tasks)).

**On Wednesday,** open the `ingest` workflow:
1. Go to `prepare-outlines` → **Artifacts** → `review/map.html`. New outlines are
   coloured by satellite, recent layer outlines are grey, and the side list zooms to
   each date. `review/summary.md` has the table, and the same text is in the job log.
2. If it looks right, click **Approve** on `hold-for-review`. The layer is committed
   and the source files are archived.
3. If it doesn't, **Cancel** the workflow. Nothing changes and the files stay in place.
   To drop specific false positives for good, add `<YYYY-MM-DD> <Satelite>` lines to
   `config/exclusions.txt`. Then **Trigger Pipeline** with `run` = `ingest` again.

## Layer history

Every published version of the layer is a commit that touches
`data/turbidity_outlines.geojson`:

```bash
git log --format='%ad %s' --date=short -- data/turbidity_outlines.geojson
git show <commit>:data/turbidity_outlines.geojson > layer-at-that-time.geojson
```

- **Updates up to 2026-08-09** came from the manual process. They were imported from
  its dated snapshots, and each commit carries the date that snapshot was made.
  - Early 2024 updates were reprocessed several times, so feature counts go down as
    well as up.
  - A few updates added nothing and only shifted coordinates slightly, because the old
    process re-unioned everything on every run.
- **Later updates** are the approved `ingest` commits. Each one links to its CircleCI
  review.

The layer is written one feature per line, so `git diff` shows exactly which outlines
an update added.

## Common tasks

**Run one satellite by hand.** Trigger Pipeline on `main` with `run` = `gee-monitor` and
`satellite` = `landsat`, `sentinel2` or `planet`. Don't start a satellite while its previous
run is still going: two Planet jobs would order the same days.

**Re-run a satellite day.** Delete its marker and trigger `gee-monitor`:

```bash
gcloud storage rm gs://akoakoa-turbidity/state/sentinel2/2026-10-01.json
```

If that satellite/date is already in the layer, first remove its features from
`data/turbidity_outlines.geojson` in a commit. Otherwise the ingest treats the new
export as a duplicate.

**Restore an archived export:**

```bash
gcloud storage cat gs://akoakoa-turbidity/archive/planet/2026/vector/2026-09-22.geojson.gz | gunzip > 2026-09-22.geojson
```

Each archive object keeps the original name, generation and MD5 in its metadata.

**Order baseline Planet imagery** (one-off):
`PLANET_API_KEY=... uv run python tools/order_planet_baseline.py -h`

**Change schedule, lags or look-back:** edit `config/pipeline.toml`. Parallelism per
satellite is set in `.circleci/config.yml` (`nodes:`).

## Local development

You need [uv](https://docs.astral.sh/uv/). There's no conda environment any more.

```bash
uv sync                       # creates .venv from uv.lock (Python 3.12)
uv run pytest                 # offline tests

# Read-only runs use your own Google account (project owners can read the bucket).
gcloud auth application-default login

# See what the monitor would do.
uv run akk-monitor --satellite planet --dry-run

# Build a review locally from the live bucket (read-only).
uv run akk-ingest prepare --out build/ingest
xdg-open build/ingest/review/map.html
```

The `--anonymous` flag of those two commands only works against a public bucket;
`gs://akoakoa-turbidity` is private, so leave it off.

For anything that talks to Earth Engine or writes to the bucket, impersonate the service
account through Application Default Credentials. Your Google account needs
`roles/iam.serviceAccountTokenCreator` on that service account.

```bash
gcloud auth application-default login \
  --impersonate-service-account <GEE service account email>
uv run akk-auth-check --ee --gcs
PLANET_API_KEY=... uv run akk-monitor --satellite sentinel2 --days 2026-10-01
```

Install the secret-scanning pre-commit hook: `uvx pre-commit install`.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `invalid_target` / `The target service indicated by the "audience"…` | `GCP_WIF_PROVIDER` is wrong, or the pool or provider is disabled. |
| `The given credential is rejected by the attribute condition` | The run isn't on `main`, or the project ID in the provider condition is wrong. |
| `The issuer in ID Token https://oidc.circleci.com/org/<X> does not match the expected one` | The provider's issuer and audience must use the organization ID `<X>`. It's easy to swap the organization and project IDs. |
| `Gaia id not found for email` | The service-account email in the context is wrong, for example it contains `${…}` literally, or the account doesn't exist. |
| `Permission 'iam.serviceAccounts.getAccessToken' denied` | The `workloadIdentityUser` binding for that service account is missing (step 2). |
| `No CircleCI OIDC token: the job must use a context` | The job lacks `context: akk-turbidity`, or the context restrictions blocked it. |
| Earth Engine `not registered` / `permission denied` | The GEE service account lost Earth Engine access in `akoakoa-turbidity`. |
| A job hits CircleCI's time limit | Raise `nodes:` for that satellite, or lower `time_budget_minutes`. Unfinished days are retried. |
| `publish-outlines`: layer changed since this update was prepared | Someone committed to the layer after `prepare`. Re-run the ingest. |
| `publish-outlines`: expected exactly one additional SSH key | The deploy key is missing from CircleCI (step 3.4). |
| Archive job failed part-way | Safe to **Rerun**. Finished files are recognised, and nothing is deleted without a verified copy. |

## Credits

The Earth Engine processing and the outline collection scripts were written in the
original (private) `ASU-GDCS/akoakoa_turbidity` repository by Marcel König, Nick Vaughn
and colleagues at the ASU Center for Global Discovery and Conservation Science. The Planet
ordering tool builds on work by Manthan Satish (Kerner Lab) and Planet's example notebooks.

Licensed under the [Apache License 2.0](LICENSE).
