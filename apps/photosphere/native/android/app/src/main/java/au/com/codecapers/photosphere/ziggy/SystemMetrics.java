package au.com.codecapers.photosphere.ziggy;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

// The Android app's sampler: every minute, while telemetry is on, it reads the process's CPU time, resident memory, threads, file
// descriptors, sockets and the battery, submits each to the core's telemetry and flushes. It reads /proc/self as the Linux native app
// does. It uses no Android class, so the JVM tests run all of it; what needs Android is behind Platform and Core, and AndroidSampler
// is the one implementation of both.
public final class SystemMetrics {
    // The metric numbers, as the core numbers them (the Metric enum of telemetry-metrics.zig).
    static final int CPU_USAGE = 0;
    static final int MEMORY_RESIDENT = 1;
    static final int THREADS = 2;
    static final int FILE_DESCRIPTORS = 3;
    static final int SOCKETS = 4;
    static final int BATTERY_LEVEL = 5;
    static final int BATTERY_CHARGING = 6;

    private SystemMetrics() {
    }

    // Where the sampler reads from, so a test can point it at files of its own.
    static final class Sources {
        // The file of the process's CPU time (/proc/self/stat).
        final String statPath;

        // The file of the process's memory and threads (/proc/self/status).
        final String statusPath;

        // The directory with an entry for each open descriptor (/proc/self/fd).
        final String descriptorsPath;

        // How many entries of that directory are not the process's own descriptors: the descriptor that holds the directory open is
        // one.
        final long listingDescriptors;

        Sources(String statPath, String statusPath, String descriptorsPath, long listingDescriptors) {
            this.statPath = statPath;
            this.statusPath = statusPath;
            this.descriptorsPath = descriptorsPath;
            this.listingDescriptors = listingDescriptors;
        }
    }

    // What the app reads.
    static final Sources SYSTEM_SOURCES = new Sources("/proc/self/stat", "/proc/self/status", "/proc/self/fd", 0);

    // A battery as Android reports it: its level out of its scale, and whether it is charging.
    static final class Battery {
        final int level;
        final int scale;
        final boolean charging;

        Battery(int level, int scale, boolean charging) {
            this.level = level;
            this.scale = scale;
            this.charging = charging;
        }
    }

    // What the sampler needs of Android.
    interface Platform {
        // Clock ticks per second, which /proc/self/stat counts CPU time in.
        long clockTicksPerSecond() throws IOException;

        // The target of a symbolic link, or null when the link is gone.
        String readLink(String path) throws IOException;

        // The battery, or null on a device that reports none.
        Battery battery();
    }

    // Where a sample goes: the core's telemetry in the app, and a recorder in a test.
    interface Core {
        // Whether telemetry is on.
        boolean enabled();

        // Emits one metric.
        void emit(int metric, long value);

        // Sends what was emitted.
        void flush();
    }

    // CPU usage between two readings, in thousandths of a percent of one CPU: a process that used one CPU fully is 100000. A second
    // reading no later than the first is 0.
    static long cpuUsage(long previousCpuNanoseconds, long previousWallNanoseconds, long cpuNanoseconds, long wallNanoseconds) {
        if (wallNanoseconds <= previousWallNanoseconds) {
            return 0;
        }
        if (cpuNanoseconds <= previousCpuNanoseconds) {
            return 0;
        }
        return (cpuNanoseconds - previousCpuNanoseconds) * 100_000 / (wallNanoseconds - previousWallNanoseconds);
    }

    // The user and system CPU time in the text of /proc/self/stat, in clock ticks, or -1 when it does not parse. The second field is
    // the command name in brackets, which may hold spaces and brackets, so the fields are counted from the last closing bracket.
    static long parseCpuTicks(String statText) {
        int nameEnd = statText.lastIndexOf(')');
        if (nameEnd < 0) {
            return -1;
        }
        // After the bracket: state (field 3), then fields 4 and on. utime and stime are fields 14 and 15, the 12th and 13th after
        // the state.
        String[] fields = statText.substring(nameEnd + 1).trim().split(" +");
        if (fields.length < 13) {
            return -1;
        }
        try {
            return Long.parseLong(fields[11]) + Long.parseLong(fields[12]);
        }
        catch (NumberFormatException error) {
            return -1;
        }
    }

    // The number after a key in the text of /proc/self/status, such as "VmRSS:" or "Threads:", or -1 when the key is not there or what
    // follows it is not a number. The unit after the number, kB, is not read.
    static long parseStatusNumber(String statusText, String key) {
        for (String line : statusText.split("\n")) {
            if (line.startsWith(key)) {
                String[] fields = line.substring(key.length()).trim().split("\\s+");
                try {
                    return Long.parseLong(fields[0]);
                }
                catch (NumberFormatException error) {
                    return -1;
                }
            }
        }
        return -1;
    }

    // Whether a link target is a socket: /proc/self/fd entries of sockets link to "socket:[inode]".
    static boolean isSocketLink(String linkTarget) {
        return linkTarget.startsWith("socket:");
    }

    // The level of the battery in percent from the sticky battery broadcast's level and scale, or -1 when either is not given.
    static int batteryPercent(int level, int scale) {
        if (level < 0) {
            return -1;
        }
        if (scale <= 0) {
            return -1;
        }
        return level * 100 / scale;
    }

    // Reads a file whole. A /proc file reports a size of 0, so it is read until it ends.
    static String readFile(String path) throws IOException {
        try (InputStream input = new FileInputStream(path)) {
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int length = input.read(buffer);
            while (length > 0) {
                output.write(buffer, 0, length);
                length = input.read(buffer);
            }
            return output.toString(StandardCharsets.UTF_8.name());
        }
    }

    // The CPU time the process has used, in nanoseconds, from the stat file.
    static long readCpuNanoseconds(Sources sources, Platform platform) throws IOException {
        long ticks = parseCpuTicks(readFile(sources.statPath));
        if (ticks < 0) {
            throw new IOException(sources.statPath + " has an unexpected form");
        }
        return ticks * 1_000_000_000L / platform.clockTicksPerSecond();
    }

    // Reads every metric and submits each to the core. CPU usage needs the reading before, which previous holds as { CPU nanoseconds,
    // wall nanoseconds } and is replaced with the one read. A metric that cannot be read is reported on standard error and skipped,
    // and the others are still submitted.
    static void sampleAll(Sources sources, Platform platform, long[] previous, Core core) {
        try {
            long cpuNanoseconds = readCpuNanoseconds(sources, platform);
            long wallNanoseconds = System.nanoTime();
            core.emit(CPU_USAGE, cpuUsage(previous[0], previous[1], cpuNanoseconds, wallNanoseconds));
            previous[0] = cpuNanoseconds;
            previous[1] = wallNanoseconds;
        }
        catch (IOException error) {
            System.err.println("Telemetry: CPU time could not be read: " + error);
        }
        try {
            String status = readFile(sources.statusPath);
            long residentKilobytes = parseStatusNumber(status, "VmRSS:");
            long threads = parseStatusNumber(status, "Threads:");
            if (residentKilobytes < 0 || threads < 0) {
                throw new IOException(sources.statusPath + " has an unexpected form");
            }
            core.emit(MEMORY_RESIDENT, residentKilobytes * 1024);
            core.emit(THREADS, threads);
        }
        catch (IOException error) {
            System.err.println("Telemetry: memory and threads could not be read: " + error);
        }
        try {
            String[] descriptors = new File(sources.descriptorsPath).list();
            if (descriptors == null) {
                throw new IOException(sources.descriptorsPath + " could not be listed");
            }
            long open = 0;
            long sockets = 0;
            for (String descriptor : descriptors) {
                String target = platform.readLink(sources.descriptorsPath + "/" + descriptor);
                // A descriptor can be closed between the listing and this read, which leaves nothing to count.
                if (target != null) {
                    open++;
                    if (isSocketLink(target)) {
                        sockets++;
                    }
                }
            }
            core.emit(FILE_DESCRIPTORS, open - sources.listingDescriptors);
            core.emit(SOCKETS, sockets);
        }
        catch (IOException error) {
            System.err.println("Telemetry: descriptors could not be read: " + error);
        }
        Battery battery = platform.battery();
        if (battery != null) {
            int percent = batteryPercent(battery.level, battery.scale);
            if (percent >= 0) {
                core.emit(BATTERY_LEVEL, percent);
                if (battery.charging) {
                    core.emit(BATTERY_CHARGING, 1);
                }
                else {
                    core.emit(BATTERY_CHARGING, 0);
                }
            }
        }
    }

    // One wake of the sampler: when the core says telemetry is on, samples every metric and flushes. Returns whether it sampled.
    static boolean sampleWhenEnabled(Sources sources, Platform platform, long[] previous, Core core) {
        if (!core.enabled()) {
            return false;
        }
        sampleAll(sources, platform, previous, core);
        core.flush();
        return true;
    }

    // The sampler: takes the first CPU reading, then sleeps the interval, up to wakesMax times, and on each wake samples when
    // telemetry is on. Returns how many wakes it made. The app gives it a number of wakes that it never reaches.
    static long run(Sources sources, Platform platform, Core core, long intervalMilliseconds, long wakesMax) {
        long[] previous = new long[] { 0, 0 };
        try {
            previous[0] = readCpuNanoseconds(sources, platform);
            previous[1] = System.nanoTime();
        }
        catch (IOException error) {
            System.err.println("Telemetry: the sampler could not start: " + error);
            return 0;
        }
        long wakes = 0;
        while (wakes < wakesMax) {
            try {
                Thread.sleep(intervalMilliseconds);
            }
            catch (InterruptedException error) {
                System.err.println("Telemetry: the sampler stopped: " + error);
                return wakes;
            }
            wakes++;
            sampleWhenEnabled(sources, platform, previous, core);
        }
        return wakes;
    }
}
