import java.util.Arrays;
import java.util.SortedSet;
import java.util.TreeSet;

public final class XPinRingTest {
    static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    static SortedSet<Long> times(Long... values) {
        return new TreeSet<>(Arrays.asList(values));
    }

    public static void main(String[] args) {
        String core = "voltage: 4000\nXPIN_CURRENT_NOW=1000000\nXPIN_VOLTAGE=\n";
        XPinCommand stalled = XPinCommand.read(300, "sh", "-c",
                "printf '" + core + "XPIN_CURRENT_AVG=123'; exec sleep 2");
        check("timeout".equals(stalled.error) && stalled.batteryText().equals(core));
        check(new XPinCommand("voltage: 4000\nXPIN_CURRENT_NOW=123\n", "timeout")
                .batteryText().equals("XPIN_BATTERY_ERROR=timeout\n"));
        check(XPinCommand.battery("printf '" + core + "'").equals(core));
        check(XPinCommand.battery("exit 1").equals("XPIN_BATTERY_ERROR=exit\n"));
        System.out.println("PASS complete battery fields on optional query stall, reject partial and failed replies");
        XPinRing ring = new XPinRing();
        check(Arrays.equals(ring.snapshot("T", 0), new String[]{"WAIT"}));
        for (int i = 0; i < 120; i++) ring.publish("sample" + i);
        String[] pending = ring.snapshot("T", 0);
        check(Arrays.equals(pending, ring.snapshot("T", 0)));
        for (int i = 120; i < 365; i++) ring.publish("sample" + i);
        String[] recent = ring.snapshot("T", 0);
        check(pending.length == 122 && recent.length == 122);
        for (int i = 0; i < 120; i++) {
            check(pending[i+1].equals("sample" + i));
            check(recent[i+1].equals("sample" + (245+i)));
        }
        check(Arrays.equals(ring.snapshot("T", 364), new String[]{"XPHEAD T 364", "sample364", "XPEND"}));
        check(Arrays.equals(ring.snapshot("T", 365), new String[]{"XPHEAD T 364", "XPEND"}));

        XPinRing.Delta delta = new XPinRing.Delta();
        check(delta.reduce("A", times(1L,2L,3L)).equals(times(1L,2L,3L)));
        check(delta.reduce("A", times(2L,3L,4L)).equals(times(3L,4L)));
        check(delta.reduce("A", times(3L,4L)).equals(times(4L)));
        // A missing endpoint must stay missing, even if an older frame exists.
        check(delta.reduce("A", times(2L,6L,7L)).equals(times(6L,7L)));
        check(delta.reduce("B", times(2L,7L,9L)).equals(times(2L,7L,9L)));
        check(delta.reduce("B", times(1L,2L)).equals(times(1L,2L)));
        System.out.println("PASS Android 120-slot snapshots, retry, rollover and real frame overlap");
    }
}
