# Apple native apps' system metrics sampler

`Sources/PhotosphereSystemMetrics/SystemMetrics.swift` is the sampler both the macOS and the iOS native app compile (see [Telemetry](../../../../docs/telemetry.md)). The two Xcode projects reference this one file, and name `Sources/CTelemetry/include/photosphere-telemetry.h` as their bridging header, which declares the three functions of the core's library the sampler calls.

## Tests

`Package.swift` is a Swift package of the sampler and its tests. It replaces the core's three functions with the stand-ins in `Sources/CTelemetry/stub.c`, which record what they are called with.

Run them on a Mac with `bun run test:swift` from the repository root, or `swift test` in this directory. `bun run test:everything` runs them on a Mac when anything here changed. The battery code that reads UIKit runs on iOS alone; the arithmetic it uses (`batteryFromDevice`) is tested here.
