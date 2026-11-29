package au.com.codecapers.photosphere.ziggy;

import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.BatteryManager;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import java.io.IOException;

// The sampler's Android side: what SystemMetrics needs of the platform and of the core, and the thread that runs it. It is all calls
// into Android and the core's library, so no JVM test runs it; the smoke test of the app on Android does.
final class AndroidSampler implements SystemMetrics.Platform, SystemMetrics.Core {
    // Milliseconds between samples, and between flushes.
    private static final long SAMPLE_INTERVAL_MILLISECONDS = 60_000;

    private final Context context;

    private AndroidSampler(Context context) {
        this.context = context;
    }

    @Override
    public long clockTicksPerSecond() {
        return Os.sysconf(OsConstants._SC_CLK_TCK);
    }

    @Override
    public String readLink(String path) throws IOException {
        try {
            return Os.readlink(path);
        }
        catch (ErrnoException error) {
            if (error.errno == OsConstants.ENOENT) {
                return null;
            }
            throw new IOException(path + " could not be read as a link", error);
        }
    }

    // The sticky broadcast of battery changes, which needs no receiver registered to be read once.
    @Override
    public SystemMetrics.Battery battery() {
        Intent battery = context.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        if (battery == null) {
            return null;
        }
        return new SystemMetrics.Battery(
            battery.getIntExtra(BatteryManager.EXTRA_LEVEL, -1),
            battery.getIntExtra(BatteryManager.EXTRA_SCALE, -1),
            battery.getIntExtra(BatteryManager.EXTRA_STATUS, -1) == BatteryManager.BATTERY_STATUS_CHARGING);
    }

    @Override
    public boolean enabled() {
        return Telemetry.enabled();
    }

    @Override
    public void emit(int metric, long value) {
        Telemetry.emit(metric, value);
    }

    @Override
    public void flush() {
        Telemetry.flush();
    }

    // Starts the sampler thread, which runs for the life of the app. The core's library is loaded before this is called.
    static void start(Context context) {
        final AndroidSampler sampler = new AndroidSampler(context);
        Thread thread = new Thread(new Runnable() {
            @Override
            public void run() {
                SystemMetrics.run(SystemMetrics.SYSTEM_SOURCES, sampler, sampler, SAMPLE_INTERVAL_MILLISECONDS, Long.MAX_VALUE);
            }
        }, "telemetry-sampler");
        thread.setDaemon(true);
        thread.start();
    }
}
