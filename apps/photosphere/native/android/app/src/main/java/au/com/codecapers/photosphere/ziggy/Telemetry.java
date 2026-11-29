package au.com.codecapers.photosphere.ziggy;

// The core library's telemetry functions, which the sampler calls on its own thread. The core exports each under the JNI name of
// the method here (packages-zig/photosphere-core/src/lib/telemetry-metrics.zig), so a method added here needs the core to export it.
final class Telemetry {
    private Telemetry() {
    }

    // Whether telemetry is on.
    static native boolean enabled();

    // Emits one metric from the calling thread. The metric is the number the core gives it (the Metric enum of telemetry-metrics.zig).
    static native void emit(int metric, long value);

    // Sends the calling thread's metrics now.
    static native void flush();
}
