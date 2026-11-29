//
// Stand-ins for the core library's telemetry functions, for the tests of the sampler. They record what they are called with, which
// the tests read through the photosphere_stub_* functions. The apps link the core's own, not these.
//

#include "photosphere-telemetry.h"

// Whether the stand-in says telemetry is on.
static bool stub_enabled = false;

// The last metric emitted, and its value.
static uint32_t stub_metric = 0;
static uint64_t stub_value = 0;

// How many metrics were emitted and how many times the stand-in was flushed.
static uint64_t stub_emits = 0;
static uint64_t stub_flushes = 0;

bool photosphere_telemetry_enabled(void) {
    return stub_enabled;
}

void photosphere_telemetry_emit(uint32_t metric_id, uint64_t value) {
    stub_metric = metric_id;
    stub_value = value;
    stub_emits += 1;
}

void photosphere_telemetry_flush(void) {
    stub_flushes += 1;
}

void photosphere_stub_set_enabled(bool enabled) {
    stub_enabled = enabled;
}

void photosphere_stub_reset(void) {
    stub_metric = 0;
    stub_value = 0;
    stub_emits = 0;
    stub_flushes = 0;
}

uint32_t photosphere_stub_metric(void) {
    return stub_metric;
}

uint64_t photosphere_stub_value(void) {
    return stub_value;
}

uint64_t photosphere_stub_emits(void) {
    return stub_emits;
}

uint64_t photosphere_stub_flushes(void) {
    return stub_flushes;
}
