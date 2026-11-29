//
// What the tests of the sampler use to steer and read the stand-ins for the core's telemetry functions (Sources/CTelemetry/stub.c). The apps do
// not see this file: their bridging header is photosphere-telemetry.h alone.
//

#include <stdbool.h>
#include <stdint.h>

// Makes the stand-in report telemetry on or off.
void photosphere_stub_set_enabled(bool enabled);

// Forgets what was emitted and flushed.
void photosphere_stub_reset(void);

// The last metric emitted and its value.
uint32_t photosphere_stub_metric(void);
uint64_t photosphere_stub_value(void);

// How many metrics were emitted, and how many times the stand-in was flushed.
uint64_t photosphere_stub_emits(void);
uint64_t photosphere_stub_flushes(void);
