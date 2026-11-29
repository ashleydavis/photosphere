## Plan: take the two Better Stack tokens out of the code

- **2. Ingestion token (`source_token` in `telemetry.zig`).**
  - The token is always built into the code at build time. Remove the literal from `telemetry.zig`; the code refers to a build input instead. `initTelemetry` takes no token argument.
  - A build without the token has telemetry disabled.
  - The token comes from the environment variable `BETTERSTACK_SOURCE_TOKEN`, read by `build.zig` when it builds, and is built into the code. The build hands it to the telemetry code as a build option (`b.addOptions`), which is how a value from the build's environment reaches Zig code.
  - When the variable is unset the option is null, `initTelemetry` leaves telemetry disabled, and the Authorization header uses the token otherwise.
  - A developer or CI job that wants telemetry sets the variable before building; CI sets it from a secret. Everyone else builds with telemetry disabled.
  - Use a write-only source token: every shipped app contains it, so it can never be a real secret. Rotating it means a new release, and old releases keep sending with the old token until it is revoked.
- **3. Team token (query).** Only the smoke test and the prototype's end-to-end script use it, to read rows back from Better Stack. The app and the prototype's program never do.
  - `72-telemetry/test.sh` and the prototype's `e2e.sh` read `BETTERSTACK_TEAM_TOKEN` from the environment and fail loudly when it's unset. That's how the prototype's script worked before I hard-coded it.
  - Remove my hard-coded copies from the prototype, from photosphere's copy and from `test.sh`.
- **4. Not secrets.** The ingestion host and source id can stay as constants.
- **5. Release builds.** CI needs the ingestion token as a secret passed to the build. That touches the workflows, which I won't change without you asking.
