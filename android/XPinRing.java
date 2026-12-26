import java.util.SortedSet;

/** Single producer, immutable snapshots. Readers never own or advance a cursor. */
final class XPinRing {
    static final int CAPACITY = 120;
    private final String[] entries = new String[CAPACITY];
    private long head = -1;

    synchronized void publish(String row) {
        entries[(int)(++head % CAPACITY)] = row;
    }

    // Hold the lock only while copying references, never during transport I/O.
    synchronized String[] snapshot(String token, long from) {
        if (head < 0) return new String[]{"WAIT"};
        long first = Math.max(from, head - CAPACITY + 1);
        int count = first > head ? 0 : (int)(head - first + 1);
        String[] reply = new String[count + 2];
        reply[0] = "XPHEAD " + token + " " + head;
        for (int i = 0; i < count; i++) reply[i + 1] = entries[(int)((first+i) % CAPACITY)];
        reply[count + 1] = "XPEND";
        return reply;
    }

    static final class Delta {
        private String layer;
        private long last;

        SortedSet<Long> reduce(String source, SortedSet<Long> times) {
            // Keep the actual shared endpoint. Never insert a missing one:
            // the Mac must still be able to detect rollover and clock resets.
            SortedSet<Long> result = source.equals(layer) && times.last() >= last
                    ? times.tailSet(last) : times;
            layer = source;
            last = times.last();
            return result;
        }
    }
}
