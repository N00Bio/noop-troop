# Garmin Personal API (macOS, opt-in)

- **Status:** Phase 1 implemented; Phase 2 (calibration against WHOOP) designed, not built.
- **Scope:** macOS and iOS. The Android twin is explicitly out of scope for this change (parity gap).

## Phase 1: read-only pull

Garmin Connect **Personal API**: read-only access to your own data. Key created at
`connect.garmin.com/app/settings/personalApiToken` (expires, shown once).

- Token: `POST https://personal.connectapi.garmin.com/personalapitoken-service/personal-api/personal-api-key/token`
  with `Authorization: ApiKey <key>`; the body is a plain-text JWT valid 24 h.
- Data: `GET https://personal.connectapi.garmin.com/<path>` with `Authorization: Bearer <token>`.
  Wired: sleep range, HRV range, daily heart rate, daily summaries, stress range, activity list (paged).
- The response schemas are thinly documented. `GarminApiParser` (`Packages/StrandImport`, network-free)
  reads NOOP's own set of field names, every field optional; its fixtures are hand-written, not captured.
  Verify against real responses.
- A failing endpoint is reported as "skipped" and the pull continues.
- Cycling and other activity files via FIT download are not wired yet. Golf-specific data is unverified.

Opt-in follows the Oura lane: `GARMIN_CLOUD_IMPORT` is set only by the untracked
`Strand/Garmin/GarminSecrets.xcconfig` (copy of the `.example`, included from `OuraConfig.xcconfig`).
Without it no Garmin code is compiled. The fork testing build creates that file in CI. The key is
entered in the app and lives in the Keychain (`GarminKeyStore`), never logged or backed up.

## iOS

The `NOOPiOS` target compiles all of `Strand/`, so the lane, the Keychain store and the Data Sources card are
shared; the key uses the app-private Keychain (no access group). iOS adds an opt-in, default-off
"Refresh in the background" switch (`garmin.backgroundRefresh`): a `BGAppRefreshTask`
(`<bundle id>.garminrefresh`, permitted in `project.yml`) that re-pulls the last 3 days (2 days of HR),
earliest-begin 6 h, best effort. Rules live in `GarminBackgroundPolicy`; wiring in
`StrandiOS/Garmin/GarminBackgroundScheduler.swift`. A rejected key is cleared and the task cancelled.
Not compiled or run on hardware yet (no macOS in the authoring environment): needs an on-device check.

## Not mixing with WHOOP data

Garmin writes under `deviceId = "garmin-api"`, registered as `.cloudImport` (priority 2).
`DayOwnerResolver` picks exactly one owner per day, lowest priority number wins, so a day with WHOOP
data stays WHOOP's. Garmin owns only days WHOOP has no data for. `recovery`/`strain` are always nil and
Garmin's sleep score goes only to `ref_sleep_score`. Garmin values never become Charge/Effort/Rest.

## Phase 2: calibration (not built)

1. Overlap detection: windows where both devices have HR samples.
2. Time alignment: per-night lag by cross-correlating the HR series.
3. Per-metric mapping (HR, resting HR, HRV, sleep onset/duration): Theil–Sen offset and scale, stored with
   sample count and residual.
4. Confidence: show "n nights of overlap", require a minimum, refit as overlap grows.
5. Pure math in `Packages/StrandAnalytics` (`swift test`).
