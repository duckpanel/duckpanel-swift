# Duckpanel Swift

The official Swift SDK for Apple platforms for [duckpanel](https://duckpanel.io), simple and affordable product analytics.

Meets duckpanel contract 1.3. See the [conformance report](docs/conformance/contract-1.3.txt).

The Swift 6 core supports iOS 15, macOS 12, tvOS 15, watchOS 8 and visionOS 1 or later.

## Quick start

Add this Swift Package Manager dependency to `Package.swift`. Use `upToNextMinor` to accept patch updates
because minor releases during 0.x may introduce breaking changes.

```swift
.package(url: "https://github.com/duckpanel/duckpanel-swift", .upToNextMinor(from: "0.2.0"))
```

Add the product to your app target's dependencies.

```swift
.product(name: "Duckpanel", package: "duckpanel-swift")
```

Initialize with your project key and keep the client for the app session.
Events go to `Duckpanel.defaultEndpoint` (`https://ingest.duckpanel.io`).

```swift
import Duckpanel

let client = Duckpanel.initialize(projectKey: "YOUR_PROJECT_KEY")
client.track("app opened")
```

## Self-hosting

Pass your ingestion base URL as `endpoint`. Duckpanel keeps path prefixes,
so `https://example/prefix/` sends batches to `/prefix/v1/batch`.

The SDK never reads the environment automatically. To configure it from
`DUCKPANEL_ENDPOINT`, pass the raw string so the SDK can validate it.

```swift
import Duckpanel
import Foundation

let endpoint = ProcessInfo.processInfo.environment["DUCKPANEL_ENDPOINT"] ?? ""
let options = DuckpanelOptions(endpoint: endpoint)
let client = Duckpanel.initialize(projectKey: "YOUR_PROJECT_KEY", options: options)
```

A missing, empty or whitespace-only value selects the hosted default.
For any other invalid value, the client stays uninitialised, sends nothing
and never falls back to the hosted default. It logs this warning:

```text
duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment
```

You can retry with a valid endpoint using `client.initialize(projectKey:options:)`.

## Identity and event lifetimes

To set a default lifetime, use `var options = DuckpanelOptions()`, set
`options.ttl = ["months": 1]` and pass `options` at initialization.

Identify the user after sign-in and reset the client on sign-out.

```swift
client.identify("user-42")
client.track("export completed", properties: ["format": "pdf"], ttl: ["days": 7])
client.reset()
```

Lifetimes accept whole, nonnegative months, weeks and days totaling 1–3650 days.
Calendar months use UTC. The shorter of the default and event lifetime applies.
In this example, exports expire after seven days. Internal events use the default.

## Groups

Associate events and errors with up to five accounts, one per group type.
Passing properties also queues a `$group_set` event for that account.

```swift
client.group("company", id: "acme", properties: ["plan": "pro"])
client.group("team", id: "design")
client.track("export completed")
client.group("team", id: nil)
```

The export carries both accounts in `$groups`. The last call forgets the team.
Use 1–40 lowercase ASCII letters, digits or underscores for the type and
1–255 Unicode scalars for the ID. Invalid calls warn and leave accounts unchanged.

Accounts survive restarts and opt-out. While opted out, the client ignores
group calls. Reset clears all accounts. Performance events and summaries omit
groups. Recovered errors use the accounts saved for the previous run.

## Opt out

`client.optOut()` clears pending work and stops collection. The choice persists
across restarts. Call `client.optIn()` to resume and use
`await client.hasOptedOut` to read the current choice. To start with collection
disabled until consent, set `options.optOutByDefault = true` before initialization.

## Custom timings

Measure elapsed time across an operation, even if the device clock changes.

```swift
client.time("checkout")
// Complete checkout.
client.timeEnd("checkout", properties: ["cart": 3])
```

This sends a `$timing` event with the timer name and duration in milliseconds.
Use names of 1 to 255 Unicode scalars and property keys that do not start with `$`.
Starting the same name restarts it. Up to 100 timers can run at once.
Timings over 24 hours are discarded.

## Rage clicks

On iOS, three or more taps within 30 points of the first tap and no more
than one second apart trigger a `$frustration` event after one quiet second.
It records the `rage_click` kind, first target and position, tap count and
current screen when known. Set `options.frustration = false` to disable it.
Performance sampling does not affect rage clicks.

A passive gesture recogniser on each key window observes single-finger taps
without cancelling or delaying touches. It ignores multi-touch gestures and
taps in text fields, text views and search bars. To exclude an area, set
`view.duckpanelNoFrustration = true` in UIKit or apply
`.duckpanelNoFrustration()` in SwiftUI.

The target is the view's class name, optionally followed by `#` and its
`accessibilityIdentifier`, up to 120 characters in total. An
`accessibilityIdentifier` is used only when it is 1 to 40 ASCII letters,
underscores or hyphens and starts with a letter. Any other identifier, for
example one containing digits or an email address, is ignored and the target
is the class name alone. SwiftUI taps report the hosting view's class.
The SDK never reads titles, labels, text or values for the target.

macOS, tvOS, watchOS and visionOS apps have no input hook yet and send no
rage clicks. The macOS conformance adapter feeds simulated clicks directly
to the shared detector.

## Performance

Performance events count as events and exclude super properties.

| Platform | App starts | App start and screen load finish on | Frame timing |
| --- | --- | --- | --- |
| iOS, tvOS, visionOS | Cold and warm | Next display link tick | `CADisplayLink` |
| macOS 14+ | Cold and warm (after unhide) | Next display link tick | `NSScreen` display link |
| macOS 12–13 | Cold and warm (after unhide) | Next main run-loop turn | Unavailable |
| watchOS 9+ | Cold and warm | Next main run-loop turn | Unavailable |
| watchOS 8 | Unavailable | Neither measurement runs | Unavailable |

Initialize before the app becomes active to measure cold starts. `$app_start`
includes `$start_kind` and `$duration_ms`. The SDK measures hangs on every
platform in the table except watchOS 8, where lifecycle hooks are inactive.
Network measurement works on all platforms, including watchOS 8.

All five switches in `options.performance` default to on. Frame timing
(`frames`) is on by default as required by the contract. While the app is
active it runs a display link, a callback on every screen refresh, which keeps
the display at its full refresh rate and costs some battery. Set
`frames: false` to remove it; a display link then runs only for the single
frame that ends an app start or screen load.
`$frame_stats` groups frame intervals into `$buckets` by `$scene`.

```swift
var options = DuckpanelOptions()
options.performance = .init(appStart: true, screenLoad: true, hangs: true,
                            frames: false, network: true)
options.performanceSampleRate = 0.25
let analytics = Duckpanel.initialize(projectKey: "YOUR_PROJECT_KEY", options: options)
```

`performanceSampleRate` selects a fraction of installs for screen loads,
frames and network measurements. The selection persists across launches.
The rate defaults to 1 and is clamped to 0–1. Nonfinite values trigger a
warning and use 1. App starts and hangs are never sampled.

### Hangs

While the app is active, a watchdog checks the main queue. On watchOS 9+
and the other supported platforms, `$hang` reports the delay as a number
(`$duration_ms`, accurate to about 100 ms) with `$screen_name` when known.
Set `options.hangThresholdMs` to change the default threshold of 500 ms.
Values below 250 ms are raised to 250 ms with a warning. Duckpanel reports
at most one hang every 10 seconds.

### Screens

Duckpanel doesn't detect screens automatically. In SwiftUI, add
`.onAppear { analytics.screen("Cart") }`. In UIKit, call
`analytics.screen("Cart")` in `viewDidAppear(_:)`. The call starts timing
`$screen_load` (`$screen_name` and `$duration_ms`) and adds the current
screen and a breadcrumb to error reports. While opted out, it still sets the
current screen, but measures nothing and adds no breadcrumb.
Tracked events, identity changes and user property updates include the current
`$screen_name` when queued unless you supply your own value.

Keep IDs out of screen names. For URL routers, use
`analytics.screen(path: "/orders/8841?tab=2#items")`. It replaces IDs with
`*` and drops the query and fragment, recording `/orders/*`.
Use `Duckpanel.routeName(path)` to preview the name without changing screens.

### Network requests

Attach the client's `URLSessionTaskDelegate` to each task you want to measure.

```swift
let (data, response) = try await session.data(for: request, delegate: analytics.networkDelegate)
```

For a task you create yourself, attach it before calling `resume()`.

```swift
task.delegate = analytics.networkDelegate
task.resume()
```

Duckpanel sees only tasks with this delegate. It misses tasks without it,
background sessions, WKWebView, AVFoundation, Network.framework and tasks
with your own task delegate. Duckpanel doesn't use `URLProtocol` or method swizzling.

Each client keeps one delegate for its lifetime.
It collects only metrics and forwards the metrics callback to the session delegate.

`$network_stats` groups timing `$buckets` and failure counts (`$failed`) by
`$endpoint` and `$method`. The SDK's own calls are never counted. Network
measurement never reads headers or bodies, and never sends a query string. Default
endpoint names contain the host and route with IDs replaced by `*`, omitting
the scheme, credentials, query and fragment.

To group or omit requests, set `networkName` before initialization. The
callback receives the original URL (which may contain a query), uppercase
method and default name. Return only safe labels.

```swift
options.networkName = { _, method, name in
    if name.hasSuffix("/health") { return nil }
    if method == "POST" && name.hasSuffix("/orders") { return "Create order" }
    return name
}
```

Returning `nil` skips the request. Returning `""` warns once and uses the default name.

## Capture errors and flush

In a Swift `catch` block, call:

```swift
client.captureError(error, context: ["operation": "export"])
```

Except on watchOS, Duckpanel installs an uncaught Objective-C exception handler with
`NSSetUncaughtExceptionHandler`. It saves a fatal report synchronously, then
calls the previous handler. Duckpanel sends the report on the next launch.
Set `options.captureErrors = false` before initialization to disable automatic
capture. Manual capture remains available.

The error's message is sent as it is. To remove anything private from it, edit
`$error_message` in `beforeSend`.

## Native crashes

On iOS, macOS, tvOS and visionOS, Duckpanel catches `SIGSEGV`, `SIGBUS`,
`SIGILL`, `SIGFPE`, `SIGTRAP`, `SIGABRT` and `SIGSYS`. A debugger sees the
crash first. Duckpanel installs no crash handlers on watchOS.

On iOS, macOS and visionOS, Duckpanel sets up an alternate signal stack
on the main thread only, once the main queue runs the setup block. It uses
an existing alternate stack if present. A stack overflow can prevent the
handler from running before setup or on other threads. On tvOS Duckpanel
sets up no alternate stack, so stack overflows can go unreported on any thread.

Duckpanel calls an earlier signal handler after its own. If a library
replaces Duckpanel's handler, that library decides whether to call it.
Without that call, Duckpanel records nothing. Closing Duckpanel leaves
the replacement in place.

Native frames carry library names and addresses, never on-disk paths.
Native crashes and hangs have no screenshot or log attachments.

## Hang errors

Except on watchOS, a long main-thread hang can also produce a `Hang` error.
`options.hangErrorMs` defaults to 2000 ms. Zero or less disables the error.
Duckpanel raises a positive value below `hangThresholdMs` to that threshold
and logs a warning. Setting `performance.hangs` to `false` disables both
the measurement and the error. Setting `captureErrors` to `false` disables
the error while leaving measurement available.

The sampler waits until the error limit, then reads the main thread's stack
once per hang. The sampler pauses the main thread only while it reads the
thread’s registers and walks its stack (at most 100 frames). Sampling is
off if a debugger was attached at the first sample. The sampler checks
only once. If you initialize the SDK off the main
thread, a hang that begins before the first watchdog tick has no stack.
If the app is killed while a sampled hang is still in progress, Duckpanel
reports a fatal `Hang` on the next launch.

## Exit records

On iOS, tvOS and visionOS, Duckpanel can report a probable out-of-memory
kill on the next launch. The previous run must have started without a
debugger, last been in the foreground and left no clean exit, crash or
saved hang. The app version, build, OS build and boot session must all be
known and unchanged. This inference is unproven on a real device so far.

Duckpanel skips this inference in simulators and for iPad and Catalyst
apps running on a Mac. On macOS a Force Quit looks the same as a memory
kill. Neither macOS nor watchOS supports this inference.

Duckpanel sends at most one fatal report per death. A crash takes precedence over an exit
record, which takes precedence over a saved hang.

## Readable native crashes

Keep **DWARF with dSYM File** as the Debug Information Format for Release.
Add a Run Script phase after dSYM generation in your app target.

```sh
"${BUILD_DIR%/Build/*}/SourcePackages/checkouts/duckpanel-swift/tools/upload-symbols.sh"
```

Supply `DUCKPANEL_UPLOAD_TOKEN` through the environment or a private build
setting. Never commit it. Set `DUCKPANEL_URL` for a self-hosted service.
To upload symbols, disable User Script Sandboxing for the phase in the
target's build settings (`ENABLE_USER_SCRIPT_SANDBOXING = NO`). With
sandboxing enabled, the script warns and uploads no symbols. It still
registers the release.

The script checks each symbol file and uploads missing files. The same Run
Script phase also [registers the release](#releases), even without dSYMs.
Without a token it sends nothing. Failures produce build warnings.
For a manual upload with Node, the JS CLI command is
`duckpanel symbols upload <path…> [--url U] [--wait [--timeout S]]`.
For Apple libraries, expect names supplied by the device or a library
name and address.

## Releases

With `DUCKPANEL_UPLOAD_TOKEN` set, the phase registers each build unless its
configuration is named `Debug` (in any letter case). It reads the built app's
`Info.plist` and uses `<version> (<build>)`, the SDK's default `$release`.
Without a build number it registers the version alone. Nothing is written
into the app.

If you set `options.release` or `options.appVersion`, set `DUCKPANEL_RELEASE`
in the phase to match the full release name the app sends. Outside Xcode,
you need `DUCKPANEL_RELEASE` unless you supply the Xcode version settings
or the path to the built plist. Names over 200 characters are skipped.

With user script sandboxing enabled, add `$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)`
as an input file. If the script can't read it, it uses `MARKETING_VERSION`
and `CURRENT_PROJECT_VERSION`. The script includes the commit, branch and
repository when available from `git` or CI environment variables. The script uses
`git` only when the repository tracks the project folder. If the repository
is in the project folder itself, sandboxing prevents the script from reading
it. The script skips `git` there and relies on CI variables for these details
unless you disable sandboxing for the phase. The script strips user names,
passwords and query tokens from repository addresses.

With an upload token and a project tracked by Git, registration also sends
commits since the last registered release on the branch. This includes commit
IDs, author names and email addresses, timestamps, messages (up to 4,000
characters) and changed file names. File contents and diffs are never sent.
The server stores only a hash of each email address. Set
`DUCKPANEL_UPLOAD_COMMITS=false` to skip the list. The script checks a
five-second budget between Git commands but cannot interrupt a hung Git
process. If sending the list fails, the script registers without it and the
build continues.

Use an absolute `http` or `https` address without a query or fragment for
`DUCKPANEL_URL`. Otherwise the script warns once and sends nothing.
Registration without commits runs once with a 10-second timeout.
A registration failure warns and never fails the build. The script never
prints the upload token.

## Screenshots and logs

Both switches are off by default. Enable either before initialization.

```swift
var options = DuckpanelOptions()
options.attachScreenshot = true
options.attachLogs = true
options.noScreenshotOn = ["Checkout*", "Account"]
options.beforeAttachment = { info in
  if info.kind == .log { info.lines.removeAll { $0.contains("token=") } }
  return true
}
```

By default, Duckpanel captures attachments only for uncaught Objective-C
exceptions, at the crash, and sends them on the next launch. Set
`options.attachOn = .all` to include handled errors. Hangs and native
signal crashes never get attachments. watchOS supports logs only.

Screenshots are JPEGs up to 1,280 pixels on the longest side and 300 KiB.
`noScreenshotOn` matches the whole screen name, case-sensitively. Only
`*` is special. It matches zero or more characters. A nonempty list also
blocks screenshots when the screen name is unknown.

Masking blacks out text, images, input fields (including secure fields),
web views and content Duckpanel cannot classify. If masking fails,
Duckpanel skips the screenshot. On UIKit or AppKit, mark views like this.

```swift
paymentView.duckpanelCapture = .noCapture  // Skip the screenshot while visible
profileView.duckpanelCapture = .masked    // Cover this area
logoView.duckpanelCapture = .unmasked     // Reveal content entirely inside it
```

SwiftUI equivalents are `.duckpanelNoCapture()`, `.duckpanelMasked()`
and `.duckpanelUnmasked()`. **Use unmasked areas only for public content.
Setting `options.mask = false` disables all masking and can expose sensitive data.**

**Your own log text leaves the device.** Duckpanel reads up to the newest
500 unified log lines from this process in the last 10 minutes. This includes
`Logger`, `os_log` and `NSLog`, excluding Apple subsystems and `print` output.
Reading the log can take a second or more, so `attachLogs` slows capture.

Use `beforeAttachment` to edit log lines as above. Return `false` or throw
to drop an attachment. Duckpanel holds attachments in memory, saving crash
files on disk until the next launch. It uploads only what the server asks
for. Both `optOut()` and `reset()` delete pending attachments.

## Offline storage

Duckpanel appends each queued event to `<name>.journal` beside the state
file `<name>` before `track` returns. Calls from a callback already on the
client queue run later to avoid deadlock.

Duckpanel combines nearby events into one snapshot about 100 ms after the
last event. Identity and consent changes, batch updates, flushes and app
background saves write a snapshot immediately. Older state files without
`journal_seq` or a journal still load.

A hard kill preserves completed writes. Duckpanel skips `fsync`, so a power
cut may lose about the last 100 ms of events.

## App lifecycle

`Duckpanel.initialize` automatically saves queued events synchronously and
starts an asynchronous flush when the app receives these notifications.

- iOS, tvOS and visionOS apps resign active, enter the background or terminate.
- macOS apps resign active or terminate.
- watchOS 9 and later apps enter the background. On watchOS 8, call
  `await client.flush()` explicitly before suspension.

UIKit background sends request extra execution time. The network request
never blocks the main thread. Duckpanel retries queued work after offline periods.

## App and device metadata

Set `options.appVersion` to override `$app_version`. Otherwise Duckpanel reads
`CFBundleShortVersionString` from the main bundle and omits the property when
unavailable. It reads `$device_model` from `hw.model` on macOS and `hw.machine`
elsewhere. Where available, `$screen` gives the main screen size in points
(for example, `390x844`). The environment defaults to `development` in simulators
and `production` elsewhere. Set `options.environment` to override it.

Every event, including performance summaries, carries `$release` and `$update_id`
when available. Set these with `options.release` and `options.updateID`. Without
an explicit release, Duckpanel combines the resolved app version and
`CFBundleVersion` as `2.1 (42)` when both are nonempty. Otherwise it omits the release.

Every event includes `$environment` outside production. Errors include it even in
production. Recovered reports use only metadata saved from the previous run.

## Development

Run `./scripts/check.sh` for the macOS build and tests, simulator builds for
iOS, tvOS, watchOS and visionOS, the iOS test suite, dependency audit and
contract report. The simulator gate skips when no iPhone simulator is available.

See the [maintainer guide](docs/release.md) for the local release dry run.
