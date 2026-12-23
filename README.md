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

## Screens

Call `client.screen("Checkout")` to include the current screen and a breadcrumb in error reports.
Names are sent as given, so keep IDs out of them. For apps that route by URL or deep link,
`client.screen(path: "/orders/8841?tab=2")` records `/orders/*`. Use `Duckpanel.routeName(path)`
to get the same name without changing the current screen.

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
