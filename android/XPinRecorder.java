import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.SystemClock;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.*;
import java.util.regex.*;
import java.util.zip.ZipFile;

/**
 * Short-lived app_process worker. No network listener, package installation or global
 * counters. Each run owns one randomly named 0700 directory created by ADB.
 */
public final class XPinRecorder {
    final String channel = UUID.randomUUID().toString();
    final XPinRing ring = new XPinRing();
    final XPinRing.Delta delta = new XPinRing.Delta();
    private static final Pattern BATTERY = Pattern.compile(
            "(?i)^(voltage|status|charge counter|ac powered|usb powered|wireless powered|battery current|current now|current_now)\\s*:.*");
    volatile String flags;
    final CountDownLatch finished = new CountDownLatch(1);
    static final long SECOND = 1000000000L;
    final File root;
    final String token, manual, hardware;
    final Pattern target;
    final List<String> windows = new ArrayList<>();
    volatile boolean stop;
    volatile boolean refreshing;
    volatile long lease = SystemClock.elapsedRealtimeNanos();
    String layer = "";
    long nextScan;

    XPinRecorder(File root, String token, String pkg, String manual) throws IOException {
        this.root = root;
        this.token = token;
        this.manual = manual;
        target = Pattern.compile("(?<![a-zA-Z0-9_.])" + Pattern.quote(pkg) + "(?![a-zA-Z0-9_.])");
        // The same bundled probe is used by direct ADB. Never accept scripts
        // from the control channel, which carries only flags and sequence IDs.
        try (ZipFile archive = new ZipFile(new File(root, "worker.zip"));
             InputStream input = archive.getInputStream(archive.getEntry("XPinHardware.sh"))) {
            ByteArrayOutputStream script = new ByteArrayOutputStream();
            byte[] buffer = new byte[4096];
            for (int n; (n = input.read(buffer)) != -1;) script.write(buffer, 0, n);
            hardware = "\nxpin_pkg='" + pkg + "'\n" + script.toString("UTF-8");
        }
    }

    static String encode(String value) {
        return Base64.getEncoder().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }
    void write(String name, String value) throws IOException {
        File temp = new File(root, name + ".tmp");
        try (FileOutputStream f = new FileOutputStream(temp)) {
            f.write((value + "\n").getBytes(StandardCharsets.UTF_8));
        }
        if (!temp.renameTo(new File(root, name))) throw new IOException("publish");
    }
    // Session-specific Android abstract socket restricted to the shell UID. ADB only
    // carries short requests; the sampler is independent of each connection.
    void serve(LocalServerSocket server) {
        while (!stop) {
            try (LocalSocket client = server.accept()) {
                client.setSoTimeout(2000);
                if (client.getPeerCredentials().getUid() != android.os.Process.myUid()) continue;
                BufferedReader input = new BufferedReader(new InputStreamReader(client.getInputStream(), StandardCharsets.US_ASCII));
                String line = input.readLine();
                if (line == null || !line.startsWith(token + " ")) continue;
                String[] parts = line.split(" ");
                BufferedWriter output = new BufferedWriter(new OutputStreamWriter(client.getOutputStream(), StandardCharsets.UTF_8));
                if (parts.length == 2 && parts[1].equals("stop")) {
                    stop = true;
                    finished.countDown();
                    return;
                }
                if (parts.length == 2 && parts[1].equals("ping")) {
                    output.write("OK\n");
                } else {
                    if (parts.length != 3 || !parts[1].matches("b(t?|ct?h?)")) continue;
                    long from = Long.parseLong(parts[2]);
                    if (from < 0) continue;
                    flags = parts[1];
                    lease = SystemClock.elapsedRealtimeNanos();
                    for (String row : ring.snapshot(token, from)) {
                        output.write(row);
                        output.newLine();
                    }
                }
                output.flush();
            } catch (IOException | NumberFormatException ignored) {
                // A broken reader never consumes an entry or stops sampling.
            }
        }
    }

    static String run(String... args) {
        int budget = args.length > 3 && "-f".equals(args[3]) ? 1800 : 900;
        XPinCommand result = XPinCommand.read(budget, args);
        return result.error == null ? result.text : "";
    }

    static final Pattern SPACE = Pattern.compile("\\s+");
    static SortedSet<Long> times(String output) {
        SortedSet<Long> result = new TreeSet<>();
        for (String line : output.split("\n")) {
            String[] fields = SPACE.split(line.trim());
            if (fields.length != 3) continue;
            try {
                long t = Long.parseLong(fields[1]);
                if (t > 0 && t != Long.MAX_VALUE) result.add(t);
            } catch (NumberFormatException ignored) {}
        }
        return result;
    }

    static String normalized(String name) {
        if (name.startsWith("RequestedLayerState{")) {
            Matcher m = Pattern.compile("#[0-9]+(?=\\s|\\})").matcher(name);
            if (m.find()) return name.substring("RequestedLayerState{".length(), m.end());
        }
        return name;
    }
    SortedSet<Long> read(String name) {
        return times(run("dumpsys", "SurfaceFlinger", "--latency", name));
    }
    void poll() {
        long deadline = System.nanoTime();
        while (!stop) {
            SortedSet<Long> result = new TreeSet<>();
            if (!manual.isEmpty()) {
                layer = manual;
                result = read(layer);
            } else if (System.nanoTime() >= nextScan) {
                nextScan = System.nanoTime() + (layer.isEmpty() ? 4 : 15) * SECOND;
                List<String> names = new ArrayList<>();
                for (String line : run("dumpsys","SurfaceFlinger","--list").split("\n")) {
                    String name = normalized(line.trim());
                    if (target.matcher(name).find() && !names.contains(name)) names.add(name);
                }
                Collections.reverse(names);
                Collections.sort(names, (a,b) -> Boolean.compare(b.contains("SurfaceView"), a.contains("SurfaceView")));
                String best = "";
                for (int i = 0; i < Math.min(6,names.size()) && !stop; i++) {
                    SortedSet<Long> candidate = read(names.get(i));
                    if (!candidate.isEmpty() && (result.isEmpty() || candidate.last() - result.last() > 250000000L)) {
                        best = names.get(i);
                        result = candidate;
                    }
                }
                if (!best.isEmpty()) layer = best;
            } else if (!layer.isEmpty()) {
                result = read(layer);
            }
            if (!result.isEmpty()) {
                StringBuilder row = new StringBuilder(encode(layer));
                for (long v : delta.reduce(layer, result)) row.append(',').append(v);
                synchronized (windows) {
                    if (windows.size() >= 16) windows.remove(0);
                    windows.add(row.toString());
                }
            }
            // Recheck a vanished layer promptly. A full history permits
            // fewer dumpsys launches while retaining overlap at 120/144 Hz.
            if (manual.isEmpty() && result.isEmpty() && !layer.isEmpty()) {
                layer = "";
                nextScan = 0;
            }
            long span = result.size() >= 100 ? result.last() - result.first() : 0;
            long period = span >= 1500000000L ? SECOND/2 : span >= 700000000L ? SECOND/4 : SECOND/5;
            deadline = advance(deadline, System.nanoTime(), period);
            sleepTo(deadline);
        }
    }

    static long advance(long deadline, long now, long period) {
        return deadline + (Math.max(0L, now - deadline) / period + 1) * period;
    }
    static void sleepTo(long deadline) {
        long left = deadline - System.nanoTime();
        if (left > 0) try { TimeUnit.NANOSECONDS.sleep(left); } catch (InterruptedException ignored) {}
    }

    String takeWindows() {
        String frames;
        synchronized (windows) {
            frames = String.join(";", windows);
            windows.clear();
        }
        return frames;
    }

    void publish(long sequence, long time, String flags, String data, String frames) {
        ring.publish(String.join("|", "XP1", token, Long.toString(sequence),
            Long.toString(time), flags, encode(data), frames, "end"));
    }

    // On some devices a forced BatteryService refresh blocks for a full
    // second. Never wait for it on the frame reader or the sample clock.
    // Discard its output: only the normal query made at each tick is recorded.
    void requestRefresh() {
        if (refreshing || stop) return;
        refreshing = true;
        Thread thread = new Thread(() -> {
            try { run("dumpsys", "battery", "get", "-f", "current_now"); }
            finally { refreshing = false; }
        }, "xpin-battery-refresh");
        thread.setDaemon(true);
        thread.start();
    }

    void capture() throws Exception {
        // The wire format uses a start-relative clock. Include suspend time in
        // sample timestamps and the lease, keeping SurfaceFlinger on its own clock.
        final long start = SystemClock.elapsedRealtimeNanos();
        long suspendOffset = start - System.nanoTime();
        write("ready", token + " " + start + " " + channel);
        Thread frameThread = new Thread(this::poll, "xpin-frames");
        frameThread.setDaemon(true);
        frameThread.start();
        long deadline = start;
        for (long seq = 0; !stop; seq++) {
            if (finished.await(Math.max(0, deadline - SystemClock.elapsedRealtimeNanos()), TimeUnit.NANOSECONDS)) break;
            long tick = SystemClock.elapsedRealtimeNanos();
            long offset = tick - System.nanoTime();
            boolean resumed = offset - suspendOffset > SECOND / 4;
            suspendOffset = offset;
            if (tick - lease > 125 * SECOND || new File(root, "stop").exists()) break;
            String flags = this.flags;
            String frames = takeWindows();
            // Use shell builtins for single-line files. Keep the same current
            // source and refresh cadence as direct recording on each device.
            boolean details = flags.contains("h");
            String script = (!details && flags.contains("c") ? "read -r cpu 2>/dev/null < /proc/stat && echo \"$cpu\"\n" : "")
                + "dumpsys battery 2>/dev/null\n"
                + "read -r c 2>/dev/null < /sys/class/power_supply/battery/current_now\n"
                + "echo XPIN_CURRENT=$c\n"
                + "if [ -z \"$c\" ]; then c=$(dumpsys battery get current_now 2>/dev/null); echo XPIN_CURRENT_NOW=$c; fi\n"
                + "read -r v 2>/dev/null < /sys/class/power_supply/battery/voltage_now\n"
                + "echo XPIN_VOLTAGE=$v\n"
                + "n=${c#-}; case $n in ''|*[!0-9]*) n=0;; esac\n"
                + "if ! { [ \"$n\" -ge 100000 ] && [ \"$n\" -le 50000000 ]; } 2>/dev/null; then "
                + "echo XPIN_CURRENT_AVG=$(dumpsys battery get current_average 2>/dev/null); fi";
            // Optional counters come last so they cannot invalidate a complete
            // battery snapshot if a device node responds slowly.
            String data = XPinCommand.battery(details ? script + hardware : script);
            if (data.contains("XPIN_CURRENT_NOW=")) requestRefresh();
            StringBuilder keep = new StringBuilder();
            if (resumed) keep.append("XPIN_RESUMED=1\n");
            for (String line : data.split("\n")) {
                String field = line.trim();
                if (field.startsWith("XPIN_") || field.startsWith("cpu ") ||
                    (flags.contains("t") && field.startsWith("temperature:")) ||
                    BATTERY.matcher(field).matches()) {
                    keep.append(field).append('\n');
                }
            }
            data = keep.toString();
            publish(seq, tick, flags, data, frames);
            deadline = advance(deadline, SystemClock.elapsedRealtimeNanos(), SECOND);
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 4 || !args[3].matches("b(t?|ct?h?)") || !args[0].matches("[0-9A-F-]{36}") || !args[1].matches("[a-zA-Z0-9_.]+")) return;
        File dir = new File("/data/local/tmp/xpin-perf-" + args[0]);
        XPinRecorder recorder = new XPinRecorder(dir, args[0], args[1], args[2]);
        recorder.flags = args[3];
        try (LocalServerSocket server = new LocalServerSocket("xpin-" + recorder.channel)) {
            Thread listener = new Thread(() -> recorder.serve(server), "xpin-local");
            listener.setDaemon(true);
            listener.start();
            recorder.capture();
        } finally {
            recorder.stop = true;
            File[] files = dir.listFiles();
            if (files != null) for (File f : files) {
                if (f.getName().matches("(ready|stop|worker.zip)(\\.tmp)?")) f.delete();
            }
            dir.delete();
        }
    }
}
