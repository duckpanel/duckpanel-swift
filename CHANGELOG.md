# Changelog

## 0.2.0 (2026-12-31)

This release moves the SDK to contract 1.3. You can time your own operations, name the current screen, attach accounts to events with groups, and have every event carry its release and environment. Apple apps gain crash, hang and exit reports, optional screenshots and logs, and a default release of `<version> (<build>)`. The details follow.

- Measure custom durations with `time(_:)` and `timeEnd(_:properties:)`.
- Set the current screen with `screen(_:)` or normalize a route with
  `screen(path:)`. Preview the normalized name with `Duckpanel.routeName(_:)`.
- Error reports include `$mechanism` and, when known, `$screen_name`.
  Stack frame columns now start at zero.
- `track` refuses reserved performance event names.
- Configure performance switches with `performance` and sampling with
  `performanceSampleRate`.
- Measure app starts (`$app_start`), screen loads (`$screen_load`), hangs
  (`$hang`) and frame intervals (`$frame_stats`) on supported platforms.
- Set the minimum hang duration with `hangThresholdMs`.
- Attach `networkDelegate` to individual URLSession tasks for `$network_stats`.
  Use `networkName` to rename endpoints or omit requests.
- Opt in to screenshots and unified logs on error reports. watchOS supports logs only.
- Exclude screens, mask sensitive views and filter attachments before upload.
- Log attachments no longer repeat a log entry the system returns twice.
- Capture fatal signals on iOS, macOS, tvOS and visionOS and upload dSYMs
  from an Xcode Run Script phase with `tools/upload-symbols.sh`.
- Report long hangs as errors with `hangErrorMs` and recover interrupted
  hangs as fatal errors on the next launch.
- Infer probable out-of-memory kills on iOS, tvOS and visionOS devices.
- Reports sent at the next launch about the previous run (a saved crash, a saved
  hang or the system's exit record) now carry that run's release, app version and
  session, and leave out any of these the run did not save.
- Those reports also carry the time the crash, hang or exit happened in that run
  and that run's environment.
- Mark the first event of each session with `$session_start` and warn when dropping reserved properties.
- Default `$release` to the app version and build number when both are available.
  Errors that previously had no release can now change the release list of an
  existing unresolved issue.
- Include available release and update IDs on every event, along with non-production
  environments. Simulator events now include `$environment: development` by default.
- Remember accounts with `group` and include them on ordinary events and errors.
- Include the current `$screen_name` on tracked events, identity changes and user property updates.
- Observe taps on iOS for rage clicks and allow UIKit and SwiftUI views to opt out.
- Detect rage clicks and send `$frustration` events unless disabled.
  Apps on macOS, tvOS, watchOS and visionOS do not send rage clicks yet.
- Register the build's release, with its commit, branch and repository, from
  the Xcode Run Script phase of `tools/upload-symbols.sh`.

## 0.1.0 (2026-12-21)

Initial Swift SDK for iOS, macOS, tvOS, watchOS and visionOS, meeting
duckpanel contract 1.2.

- Use the hosted ingestion endpoint by default or supply a custom URL.
  An invalid URL triggers a warning and leaves the client uninitialized.
- Track events with configurable lifetimes, identify users, update user
  properties and persist device opt-out across launches.
- Journal events offline, combine nearby writes into snapshots and deliver
  gzip-compressed batches with retries.
- Save and flush queued events automatically on supported app lifecycle notifications.
- Read the app version, device model and screen size when available and
  default to development in simulators.
- Capture errors manually and save uncaught Objective-C exceptions for
  reporting on the next launch.
- Send commit lists when registering releases from Xcode. Set
  `DUCKPANEL_UPLOAD_COMMITS=false` to opt out.
