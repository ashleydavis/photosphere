package au.com.codecapers.photosphere.ziggy;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertTrue;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import org.junit.Test;

// Plain-JVM tests for the sampler, which uses no Android class: the parsers, the arithmetic, and the sampling and the loop, run
// over files in a temporary directory and a stand-in for the platform and the core.
public final class SystemMetricsTest {
    // A stand-in for Android: a clock tick rate, the targets of the descriptor links, and a battery.
    private static final class FakePlatform implements SystemMetrics.Platform {
        long ticksPerSecond = 100;
        String socketTarget = "socket:[1]";
        String otherTarget = "/dev/null";
        boolean linksFail = false;
        boolean fourIsGone = false;
        boolean ticksFail = false;
        SystemMetrics.Battery battery = null;

        @Override
        public long clockTicksPerSecond() throws IOException {
            if (ticksFail) {
                throw new IOException("no clock");
            }
            return ticksPerSecond;
        }

        @Override
        public String readLink(String path) throws IOException {
            if (linksFail) {
                throw new IOException("no link");
            }
            if (path.endsWith("/3")) {
                return socketTarget;
            }
            if (path.endsWith("/4") && fourIsGone) {
                return null;
            }
            return otherTarget;
        }

        @Override
        public SystemMetrics.Battery battery() {
            return battery;
        }
    }

    // A stand-in for the core: on or off, recording what is emitted and how often it is flushed.
    private static final class FakeCore implements SystemMetrics.Core {
        boolean on;
        final List<Integer> metrics = new ArrayList<Integer>();
        final List<Long> values = new ArrayList<Long>();
        int flushes = 0;

        FakeCore(boolean on) {
            this.on = on;
        }

        @Override
        public boolean enabled() {
            return on;
        }

        @Override
        public void emit(int metric, long value) {
            metrics.add(metric);
            values.add(value);
        }

        @Override
        public void flush() {
            flushes++;
        }

        // The value emitted for a metric, or -1 when none was.
        long valueOf(int metric) {
            int index = metrics.indexOf(metric);
            if (index < 0) {
                return -1;
            }
            return values.get(index);
        }
    }

    // Writes a file in a directory.
    private static void write(File directory, String name, String text) throws IOException {
        FileOutputStream output = new FileOutputStream(new File(directory, name));
        try {
            output.write(text.getBytes("UTF-8"));
        }
        finally {
            output.close();
        }
    }

    // A pretend machine in a temporary directory: a process that has used 10 + 20 ticks, holds 2048 kB and 3 threads, and has two
    // descriptors (3 is a socket, 4 is not).
    private static SystemMetrics.Sources makeMachine() throws IOException {
        File root = Files.createTempDirectory("system-metrics").toFile();
        write(root, "stat", "1 (fake) S 1 1 1 0 -1 4194304 1 0 0 0 10 20 0 0 20 0 1 0 5 6 7\n");
        write(root, "status", "Name:\tfake\nVmRSS:\t2048 kB\nThreads:\t3\n");
        File descriptors = new File(root, "fd");
        assertTrue(descriptors.mkdir());
        write(descriptors, "3", "");
        write(descriptors, "4", "");
        return new SystemMetrics.Sources(new File(root, "stat").getAbsolutePath(), new File(root, "status").getAbsolutePath(), descriptors.getAbsolutePath(), 0);
    }

    @Test
    public void cpuUsageIsThousandthsOfAPercentOfOneCpu() {
        // Half a CPU for 60 seconds.
        assertEquals(50_000, SystemMetrics.cpuUsage(1_000_000_000L, 10_000_000_000L, 31_000_000_000L, 70_000_000_000L));
        // Two CPUs fully used.
        assertEquals(200_000, SystemMetrics.cpuUsage(1_000_000_000L, 10_000_000_000L, 121_000_000_000L, 70_000_000_000L));
    }

    @Test
    public void cpuUsageIsZeroWhenNoTimePassedTheClockWentBackOrNoCpuWasUsed() {
        assertEquals(0, SystemMetrics.cpuUsage(5, 100, 5, 100));
        assertEquals(0, SystemMetrics.cpuUsage(5, 100, 9, 50));
        assertEquals(0, SystemMetrics.cpuUsage(5, 100, 5, 200));
        assertEquals(0, SystemMetrics.cpuUsage(5, 100, 3, 200));
    }

    @Test
    public void parseCpuTicksAddsTheUserAndSystemTicks() {
        String stat = "2847220 (cat) R 2847215 2847215 2847215 0 -1 4194304 125 0 0 0 17 5 0 0 20 0 1 0 1757970 8646656 430 18446744073709551615 1 2 3\n";
        assertEquals(22, SystemMetrics.parseCpuTicks(stat));
    }

    @Test
    public void parseCpuTicksCountsFromTheLastBracketSoANameWithBracketsAndSpacesIsRead() {
        assertEquals(300, SystemMetrics.parseCpuTicks("12 (a) b (c) S 1 1 1 0 -1 4194304 1 0 0 0 100 200 0 0 20 0 1 0 5 6 7\n"));
    }

    @Test
    public void parseCpuTicksIsMinusOneForTextThatIsNotStat() {
        assertEquals(-1, SystemMetrics.parseCpuTicks(""));
        assertEquals(-1, SystemMetrics.parseCpuTicks("no brackets here"));
        assertEquals(-1, SystemMetrics.parseCpuTicks("1 (cat) R 1 2 3"));
        assertEquals(-1, SystemMetrics.parseCpuTicks("1 (cat) R 1 1 1 0 -1 4 1 0 0 0 x 5 0"));
        assertEquals(-1, SystemMetrics.parseCpuTicks("1 (cat) R 1 1 1 0 -1 4 1 0 0 0 5 y 0"));
    }

    @Test
    public void parseStatusNumberReadsTheNumberAfterTheKey() {
        String status = "Name:\tcat\nVmRSS:\t    1720 kB\nThreads:\t4\nVmHWM:\t 99 kB\n";
        assertEquals(1720, SystemMetrics.parseStatusNumber(status, "VmRSS:"));
        assertEquals(4, SystemMetrics.parseStatusNumber(status, "Threads:"));
    }

    @Test
    public void parseStatusNumberIsMinusOneWhenTheKeyIsMissingOrItsValueIsNotANumber() {
        assertEquals(-1, SystemMetrics.parseStatusNumber("Name:\tcat\n", "VmRSS:"));
        assertEquals(-1, SystemMetrics.parseStatusNumber("VmRSS:\tmany kB\n", "VmRSS:"));
        assertEquals(-1, SystemMetrics.parseStatusNumber("VmRSS:\n", "VmRSS:"));
        assertEquals(-1, SystemMetrics.parseStatusNumber("", "VmRSS:"));
    }

    @Test
    public void isSocketLinkIsTrueForSocketLinksAlone() {
        assertTrue(SystemMetrics.isSocketLink("socket:[12345]"));
        assertFalse(SystemMetrics.isSocketLink("pipe:[12345]"));
        assertFalse(SystemMetrics.isSocketLink("/dev/null"));
        assertFalse(SystemMetrics.isSocketLink("anon_inode:[eventfd]"));
    }

    @Test
    public void batteryPercentScalesTheLevelAndIsMinusOneWhenItIsNotGiven() {
        assertEquals(87, SystemMetrics.batteryPercent(87, 100));
        assertEquals(50, SystemMetrics.batteryPercent(127, 254));
        assertEquals(-1, SystemMetrics.batteryPercent(-1, 100));
        assertEquals(-1, SystemMetrics.batteryPercent(50, -1));
        assertEquals(-1, SystemMetrics.batteryPercent(50, 0));
    }

    @Test
    public void readFileReadsAWholeFileAndFailsForOneThatIsNotThere() throws IOException {
        File file = File.createTempFile("system-metrics", ".txt");
        try {
            write(file.getParentFile(), file.getName(), "hello\n");
            assertEquals("hello\n", SystemMetrics.readFile(file.getAbsolutePath()));
        }
        finally {
            assertTrue(file.delete());
        }
        try {
            SystemMetrics.readFile(file.getAbsolutePath());
            throw new AssertionError("a file that is not there was read");
        }
        catch (IOException expected) {
            assertTrue(expected.getMessage().length() > 0);
        }
    }

    @Test
    public void readCpuNanosecondsTurnsTicksIntoNanosecondsAndRefusesATextThatIsNotStat() throws IOException {
        SystemMetrics.Sources sources = makeMachine();
        FakePlatform platform = new FakePlatform();
        // 30 ticks at 100 a second.
        assertEquals(300_000_000L, SystemMetrics.readCpuNanoseconds(sources, platform));
        platform.ticksPerSecond = 1000;
        assertEquals(30_000_000L, SystemMetrics.readCpuNanoseconds(sources, platform));
        write(new File(sources.statPath).getParentFile(), "stat", "garbage\n");
        try {
            SystemMetrics.readCpuNanoseconds(sources, platform);
            throw new AssertionError("a text that is not stat was read");
        }
        catch (IOException expected) {
            assertTrue(expected.getMessage().contains("unexpected form"));
        }
    }

    @Test
    public void sampleAllSubmitsTheExactValuesOfAPretendMachineBatteryIncluded() throws IOException {
        SystemMetrics.Sources sources = makeMachine();
        FakePlatform platform = new FakePlatform();
        platform.battery = new SystemMetrics.Battery(55, 100, true);
        FakeCore core = new FakeCore(true);
        long[] previous = new long[] { 0, 0 };
        SystemMetrics.sampleAll(sources, platform, previous, core);
        assertEquals(7, core.metrics.size());
        assertTrue(core.valueOf(SystemMetrics.CPU_USAGE) >= 0);
        assertEquals(2048 * 1024, core.valueOf(SystemMetrics.MEMORY_RESIDENT));
        assertEquals(3, core.valueOf(SystemMetrics.THREADS));
        assertEquals(2, core.valueOf(SystemMetrics.FILE_DESCRIPTORS));
        assertEquals(1, core.valueOf(SystemMetrics.SOCKETS));
        assertEquals(55, core.valueOf(SystemMetrics.BATTERY_LEVEL));
        assertEquals(1, core.valueOf(SystemMetrics.BATTERY_CHARGING));
        assertEquals(300_000_000L, previous[0]);
        assertTrue(previous[1] > 0);
    }

    @Test
    public void sampleAllReportsZeroForABatteryThatIsNotCharging() throws IOException {
        FakePlatform platform = new FakePlatform();
        platform.battery = new SystemMetrics.Battery(40, 100, false);
        FakeCore core = new FakeCore(true);
        SystemMetrics.sampleAll(makeMachine(), platform, new long[] { 0, 0 }, core);
        assertEquals(40, core.valueOf(SystemMetrics.BATTERY_LEVEL));
        assertEquals(0, core.valueOf(SystemMetrics.BATTERY_CHARGING));
    }

    @Test
    public void sampleAllSubmitsNoBatteryForADeviceWithNoneOrAnUnknownLevel() throws IOException {
        FakePlatform platform = new FakePlatform();
        FakeCore none = new FakeCore(true);
        SystemMetrics.sampleAll(makeMachine(), platform, new long[] { 0, 0 }, none);
        assertEquals(5, none.metrics.size());
        platform.battery = new SystemMetrics.Battery(-1, 100, false);
        FakeCore unknown = new FakeCore(true);
        SystemMetrics.sampleAll(makeMachine(), platform, new long[] { 0, 0 }, unknown);
        assertEquals(5, unknown.metrics.size());
        assertEquals(-1, unknown.valueOf(SystemMetrics.BATTERY_LEVEL));
    }

    @Test
    public void sampleAllSkipsWhatCannotBeReadAndStillSubmitsTheRest() throws IOException {
        SystemMetrics.Sources good = makeMachine();
        SystemMetrics.Sources missing = new SystemMetrics.Sources("/this/is/not/a/file", "/this/is/not/a/file", "/this/is/not/a/directory", 1);
        FakeCore core = new FakeCore(true);
        long[] previous = new long[] { 7, 9 };
        SystemMetrics.sampleAll(missing, new FakePlatform(), previous, core);
        assertEquals(0, core.metrics.size());
        assertEquals(7, previous[0]);
        assertEquals(9, previous[1]);

        // A status file with no memory line, and descriptor links that cannot be read.
        write(new File(good.statusPath).getParentFile(), "status", "Name:\tfake\n");
        FakePlatform platform = new FakePlatform();
        platform.linksFail = true;
        FakeCore partial = new FakeCore(true);
        SystemMetrics.sampleAll(good, platform, new long[] { 0, 0 }, partial);
        assertEquals(1, partial.metrics.size());
        assertEquals(SystemMetrics.CPU_USAGE, (int) partial.metrics.get(0));
    }

    @Test
    public void sampleAllDoesNotCountADescriptorClosedAfterTheListing() throws IOException {
        FakePlatform platform = new FakePlatform();
        platform.fourIsGone = true;
        FakeCore core = new FakeCore(true);
        SystemMetrics.sampleAll(makeMachine(), platform, new long[] { 0, 0 }, core);
        assertEquals(1, core.valueOf(SystemMetrics.FILE_DESCRIPTORS));
        assertEquals(1, core.valueOf(SystemMetrics.SOCKETS));
    }

    @Test
    public void sampleAllSubmitsNoMemoryWhenTheStatusHasNoThreadLine() throws IOException {
        SystemMetrics.Sources sources = makeMachine();
        write(new File(sources.statusPath).getParentFile(), "status", "Name:\tfake\nVmRSS:\t2048 kB\n");
        FakeCore core = new FakeCore(true);
        SystemMetrics.sampleAll(sources, new FakePlatform(), new long[] { 0, 0 }, core);
        assertEquals(-1, core.valueOf(SystemMetrics.MEMORY_RESIDENT));
        assertEquals(-1, core.valueOf(SystemMetrics.THREADS));
    }

    @Test
    public void sampleWhenEnabledReadsNothingWhileTelemetryIsOffAndSamplesAndFlushesOnceWhileItIsOn() throws IOException {
        SystemMetrics.Sources sources = makeMachine();
        FakeCore off = new FakeCore(false);
        assertFalse(SystemMetrics.sampleWhenEnabled(sources, new FakePlatform(), new long[] { 0, 0 }, off));
        assertEquals(0, off.metrics.size());
        assertEquals(0, off.flushes);
        FakeCore on = new FakeCore(true);
        assertTrue(SystemMetrics.sampleWhenEnabled(sources, new FakePlatform(), new long[] { 0, 0 }, on));
        assertEquals(5, on.metrics.size());
        assertEquals(1, on.flushes);
    }

    @Test
    public void runWakesTheGivenNumberOfTimesAndSamplesOnEachWakeWhileTelemetryIsOn() throws IOException {
        FakeCore core = new FakeCore(true);
        assertEquals(2, SystemMetrics.run(makeMachine(), new FakePlatform(), core, 1, 2));
        assertEquals(2, core.flushes);
        assertEquals(10, core.metrics.size());
    }

    @Test
    public void runSamplesNothingWhileTelemetryIsOff() throws IOException {
        FakeCore core = new FakeCore(false);
        assertEquals(3, SystemMetrics.run(makeMachine(), new FakePlatform(), core, 1, 3));
        assertEquals(0, core.flushes);
        assertEquals(0, core.metrics.size());
    }

    @Test
    public void runDoesNotStartWhenTheCpuTimeCannotBeRead() throws IOException {
        FakeCore core = new FakeCore(true);
        FakePlatform platform = new FakePlatform();
        platform.ticksFail = true;
        assertEquals(0, SystemMetrics.run(makeMachine(), platform, core, 1, 3));
        assertEquals(0, core.flushes);
    }

    @Test
    public void runStopsWhenItsThreadIsInterrupted() throws IOException {
        FakeCore core = new FakeCore(true);
        Thread.currentThread().interrupt();
        assertEquals(0, SystemMetrics.run(makeMachine(), new FakePlatform(), core, 60_000, 3));
        assertFalse(Thread.currentThread().isInterrupted());
        assertNotNull(core);
    }
}
