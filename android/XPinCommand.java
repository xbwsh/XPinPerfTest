import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.*;

/** One shell invocation. Never share partial output across attempts or sample ticks. */
final class XPinCommand {
    final String text;
    final String error;

    XPinCommand(String text, String error) {
        this.text = text;
        this.error = error;
    }

    static XPinCommand read(int budgetMs, String... args) {
        Process process = null;
        ByteArrayOutputStream data = new ByteArrayOutputStream();
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(budgetMs);
        try {
            process = new ProcessBuilder(args).redirectErrorStream(true).start();
            process.getOutputStream().close();
            final Process child = process;
            FutureTask<Void> reader = new FutureTask<>(() -> {
                byte[] block = new byte[4096];
                try (InputStream input = child.getInputStream()) {
                    for (int n; (n = input.read(block)) >= 0;) {
                        if (data.size() + n > 524288) throw new IOException("oversize");
                        data.write(block, 0, n);
                    }
                }
                return null;
            });
            Thread t = new Thread(reader, "xpin-read");
            t.setDaemon(true);
            t.start();
            if (!process.waitFor(Math.max(0, deadline - System.nanoTime()), TimeUnit.NANOSECONDS))
                return partial(data);
            reader.get(Math.max(0, deadline - System.nanoTime()), TimeUnit.NANOSECONDS);
            if (process.exitValue() == 0) return new XPinCommand(data.toString("UTF-8"), null);
            return new XPinCommand("", "exit");
        } catch (TimeoutException timeout) {
            return partial(data);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            return new XPinCommand("", "cancelled");
        } catch (Exception failure) {
            return new XPinCommand("", "io");
        } finally {
            if (process != null) process.destroy();
        }
    }

    private static XPinCommand partial(ByteArrayOutputStream data) {
        // A cutoff in the middle of a number could otherwise change its unit or value.
        String text = new String(data.toByteArray(), StandardCharsets.UTF_8);
        return new XPinCommand(text.substring(0, text.lastIndexOf('\n') + 1), "timeout");
    }

    String batteryText() {
        if (error == null) return text;
        // The voltage marker is emitted after current, voltage and charge state.
        // A slow optional average must not erase an already complete snapshot.
        if (text.contains("\nXPIN_VOLTAGE=")) return text;
        return "XPIN_BATTERY_ERROR=" + error + "\n";
    }

    static String battery(String script) {
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(940);
        XPinCommand first = read(700, "sh", "-c", script);
        if (first.error == null || first.text.contains("\nXPIN_VOLTAGE=") ||
                Thread.currentThread().isInterrupted()) return first.batteryText();
        // Retry the whole measurement once, only within the same sample budget.
        int remaining = (int) TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime());
        if (remaining < 80) return first.batteryText();
        return read(remaining, "sh", "-c", script).batteryText();
    }
}
