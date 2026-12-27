# HealthSync iOS app

The SwiftUI app reads selected Apple Health data through HealthKit, normalizes it to JSON, and queues uploads to the user's confirmed backend. SQLite stores preferences, the local device ID, HealthKit anchors, pending batches, and sync logs. Tokens are stored in Keychain. See the [upload contract](../backend/UPLOAD_API.md) for the wire format.

## Build and run

Open [`HealthSync.xcodeproj`](../HealthSync.xcodeproj) in Xcode 16 or later. Select the `HealthSync` scheme and an iOS 17+ simulator or iPhone. For a physical device, choose a signing team with HealthKit support; confirm HealthKit Background Delivery and Background Modes → Background fetch are enabled.

From the repository root, build for the simulator without signing:

```bash
xcodebuild build -project HealthSync.xcodeproj -scheme HealthSync \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

Choose a storage destination during onboarding. For local testing, use the [persistent API](../backend/README.md) or the [non-persistent request stub](../backend_stub/README.md). On the simulator, use `http://127.0.0.1:8080`; on an iPhone on the same Wi-Fi, use the Mac's LAN address and allow Local Network access when prompted. Use HTTPS for production.

## Health data and sync

- **Core** is the default on a fresh install: steps, walking/running distance, workouts, sleep, body mass, heart rate, and active energy. **Fitness** adds activity, heart fitness, and body composition types. **Everything** selects all supported types. Workouts also request read access to related energy, distance, heart rate, and effort types when supported.
- Workout GPS routes are a separate, default-off option for custom backends only. With hosted HealthSync storage selected, route access is not requested and GPS routes are not read or sent. For a custom backend, enable the workout routes option under **What leaves**, then save the selection to request route access. Routes can reveal home and frequently visited places. Each route export is limited to 100,000 points. A backend that returns `404` for route uploads is suppressed for this destination until the next app build; ordinary health sync continues. Operators upgrading the backend must run `alembic upgrade head` before starting the new API code, even if route sync is unused, because workspace reset/deletion paths reference the new tables.
- Review the selection before granting read access. To change it later, use **What leaves** on Home or in Settings and save the selection. Saving a narrower selection removes unsent samples from disabled categories but keeps deletions that remove data already exported. It does not erase samples already uploaded. HealthKit does not disclose read-permission revocations to the app; narrow the saved app selection or clear the queue to stop pending retries.
- Incremental sync advances HealthKit anchors only after the additions and deletions are durably queued. Automatic runs retry up to three previously failed batches that have cooled down for 15 minutes and up to three previously queued batches waiting for a first attempt. Use **Send them now** or **Try again** on Home to retry immediately without reading Apple Health again. Uploaded batches are pruned after seven days on app startup.
- The first launch after the credential-binding upgrade discards older pending batches whose approved credentials cannot be established. Existing custom backends require re-entering the token and choosing **Save and test** once. Changing a destination or its upload token discards its pending queue, even at the same URL. HealthKit data, saved categories and local anchors are kept. Use an explicit backfill for any missing records you intend to send to the confirmed destination.
- New installs use hourly best-effort background sync. After confirming storage and completing Apple Health setup, use **Keep screen on and sync** on Home to start the first import. HealthKit observers, `BGAppRefreshTask`, and in-app checks can start subsequent syncs. A background sync that starts while the iPhone is locked can't read Apple Health; it sends uploads already queued and is recorded as skipped (or completed when it sent uploads), not as an error. **How often** saves the background frequency as soon as you choose it. Turning background sync off cancels scheduled app refreshes and HealthKit background delivery; syncing when the app opens remains an independent option. iOS decides when to wake the app; hourly is not a guaranteed upload interval. **Activity → iOS wake-ups** distinguishes a refresh request, an actual wake, and an upload. Verify background delivery on an iPhone, not the simulator.

### Apple Shortcuts

- **Sync Now** opens HealthSync and runs an incremental sync.
- **Sync Now in Background** runs the same incremental sync without opening HealthSync if iOS runs the action. Finish initial import and save your destination and credentials first. It does not require an unlock, so an automation can run it on a locked iPhone. HealthKit can't read Apple Health while the iPhone is locked, so a locked run only sends uploads already queued and reports that new data waits for unlock. The action reports an error only when you have to act: finish setup, grant access, or fix a destination that rejected an upload. A run that finds another sync already running, or leaves uploads queued for a retry, returns that reason as its result instead of an error, so a frequent automation doesn't notify on every run. A schedule or a Shortcuts trigger is not a delivery guarantee.
- **Sync Now** and **Sync Now in Background** runs are recorded in **Activity → iOS wake-ups** with their outcome, including runs that stop before syncing (locked iPhone, a sync already running, setup not finished) and the reason. A run before the first unlock after a restart can't open HealthSync's data, so it isn't recorded. The history keeps the most recent entries only.
- **Get Last Sync Status** returns the time and result of the most recent recorded finished sync, across all sync sources. It does not start a sync or return health records, credentials, addresses or error details. It also requires an unlocked iPhone.

### Historical sync

**Daily summaries** is the default. **Original blood oxygen & HRV** exports individual blood oxygen and HRV samples with their IDs, timestamps, units, source, and metadata. Other quantity metrics still use HealthKit daily sums or averages. Blood oxygen records are discrete readings, not continuous monitoring.

Both modes process up to 30 days at a time. Original samples are read in pages of up to 100 records and each page is queued and uploaded before reading the next. In original mode, workouts and category samples are selected by start time and retain their full end time. Sleep still uses overlap queries. Start it from **Send older history** and leave HealthSync open. Home shows the progress too, and your iPhone resumes normal Auto-Lock when the sync finishes, is stopped, or HealthSync leaves the foreground.

Backfill does not delete previously uploaded daily summaries. When reading data, distinguish original samples from daily records with both a `healthkit:aggregate:` ID and `metadata.aggregation`; do not add the two together.

After an interruption, open **Send older history** and resume the earlier sync to use the saved range, data detail, and progress. Resume requires the original destination and selected data types. Custom backends must [deduplicate repeated record IDs](../backend/UPLOAD_API.md#retries-and-deletions), including across different batch export IDs.

## Shortcuts: daily statistics

**Get Daily Health Statistics** returns a fresh JSON snapshot of steps, active energy,
and resting energy for the selected local days. Start and exclusive end must be midnight
in the supplied IANA time zone; an empty time zone uses the device's current zone.
For today's result, select today's midnight through tomorrow's midnight. The snapshot
excludes records ending after the read starts when the requested period hasn't ended.
It reports the start and completion of the read and doesn't claim the current day or
available data is complete. Daily intervals still show their full calendar boundaries.

The action uses merged HealthKit cumulative statistics. It preserves fractional counts,
includes samples overlapping day boundaries, and does not add individual device samples.
Existing read permission is required. Empty categories remain empty rather than becoming
zero; HealthKit does not reveal whether read access was denied. Device-lock errors propagate.
It does not upload data, modify settings, advance anchors, or touch the pending queue.

The JSON format is `healthysync.daily-statistics.v1`, with `captured_at`,
`read_completed_at`, `data_through` (the earlier of the requested end and read start),
`timezone`, `period.from`, `period.to`, and `metrics`.
Each metric has its existing identifier, `aggregation: healthkit_cumulative_sum`, and
`samples` containing `value`, `unit`, `source`, `start_at`, and `end_at`.
Shortcuts can pass this JSON to the user's chosen destination.

## Tests

Use an installed simulator and substitute its name if needed:

```bash
xcodebuild test -project HealthSync.xcodeproj -scheme HealthSync \
  -destination 'platform=iOS Simulator,name=iPhone 16' CODE_SIGNING_ALLOWED=NO
```

Use `xcodebuild build-for-testing` instead of `xcodebuild test` to compile the tests without launching a simulator. `-only-testing:HealthSyncTests/PopulatedWorkoutExportTests` checks workout summaries with synthetic elliptical and rowing fixtures, including the final HTTP body. It neither saves workouts to Apple Health nor sends the request.

### Physical-device workout validation

`PhysicalWorkoutValidationTests` is opt-in. Grant the app HealthKit read access on the connected phone first. Use a test setup where normal app-launch behavior, including any configured sync, is acceptable.

```bash
TEST_RUNNER_HEALTHSYNC_DEVICE_VALIDATION=1 xcodebuild test \
  -project HealthSync.xcodeproj -scheme HealthSync -configuration Release \
  -destination 'id=YOUR_IPHONE_UDID' \
  -resultBundlePath /tmp/HealthSyncDeviceTests.xcresult \
  -only-testing:HealthSyncTests/PhysicalWorkoutValidationTests \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=YOUR_TEAM_ID \
  CODE_SIGN_STYLE=Automatic ENABLE_TESTABILITY=YES
```

The test compares up to 20 readable workouts with HealthKit statistics and exports field-availability counts to an XCTest attachment and `Library/Application Support/HealthSync/WorkoutValidation.json` in the app container. It skips on a simulator, without the opt-in flag, or when no workouts are readable. Coverage depends on the statistics recorded by the source apps on that device.
