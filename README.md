# Duckpanel Swift

Meets duckpanel contract 1.3. See the [conformance report](docs/conformance/contract-1.3.txt).

The Swift 6 core supports iOS 15, macOS 12, tvOS 15, watchOS 8 and visionOS 1 or later.

## Quick start

Add this Swift Package Manager dependency to `Package.swift`. Use `upToNextMinor` to accept patch updates
because minor releases during 0.x may introduce breaking changes.

```swift
.package(url: "https://github.com/duckpanel/duckpanel-swift", .upToNextMinor(from: "0.1.0"))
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

By default, Duckpanel installs an uncaught Objective-C exception handler with
`NSSetUncaughtExceptionHandler`. It saves a fatal report synchronously, then
calls the previous handler. Duckpanel sends the report on the next launch.
Set `options.captureErrors = false` before initialization to disable automatic
capture. Manual capture remains available. Duckpanel installs no POSIX signal
handlers and does not yet capture Swift runtime traps such as `fatalError`
or failed force-unwraps.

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

## Development

Run `./scripts/check.sh` for the macOS build and tests, simulator builds for
iOS, tvOS, watchOS and visionOS, the iOS test suite, dependency audit and
contract report. The simulator gate skips when no iPhone simulator is available.

See the [maintainer guide](docs/release.md) for the local release dry run.
