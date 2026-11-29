//
// The core's telemetry functions, which the macOS and iOS native apps' sampler calls. They are exported by the core's library
// (packages-zig/photosphere-core/src/lib/telemetry-metrics.zig) and the Xcode projects give this file to Swift as its bridging header.
//

#include <stdbool.h>
#include <stdint.h>

// Whether telemetry is on.
bool photosphere_telemetry_enabled(void);

// Emits one metric from the calling thread. The metric is the number the core gives it (the Metric enum of telemetry-metrics.zig).
void photosphere_telemetry_emit(uint32_t metric_id, uint64_t value);

// Sends the calling thread's metrics now.
void photosphere_telemetry_flush(void);
