# Changelog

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
