use super::*;

#[test]
fn reset_excludes_late_frames() {
    let mut f = Frames::new(true, true);
    f.select(Some(7));
    for boundary in [Some(100.), None] {
        f.reset_at(boundary);
        series(&mut f, 7, 99., 120, 2.);
        let sample = f.sample(2., Some(101.));
        assert!(sample["gameFPS"].is_null());
        assert_eq!(sample["gameIntervalsNS"], json!([]));
        series(&mut f, 7, 102., 120, 3.);
        assert_eq!(f.sample(3., Some(103.))["gameIntervalsNS"].as_array().unwrap().len(),120);
    }
}

fn header() -> Vec<u8> {
    let mut h = vec![0; 4096];
    h[..4].copy_from_slice(&V2);
    h[4..8].copy_from_slice(&2u32.to_le_bytes());
    h[20] = 1;
    for (idx, tid, pid) in [(288, 17u64, 7u32), (320, 28, 8)] {
        h[idx..idx + 8].copy_from_slice(&tid.to_le_bytes());
        h[idx + 8..idx + 12].copy_from_slice(&pid.to_le_bytes());
    }
    h
}
fn event(tid: u64, seconds: f64) -> [u8; 64] {
    let mut e = [0; 64];
    e[24..32].copy_from_slice(&seconds.to_le_bytes());
    e[40..48].copy_from_slice(&tid.to_le_bytes());
    e[48..52].copy_from_slice(&PRESENTED_FRAME.to_le_bytes());
    e
}
fn series(frames: &mut Frames, pid: u64, start: f64, hz: u32, arrival: f64) {
    for i in 0..=hz {
        frames.push(pid, start + f64::from(i) / f64::from(hz), arrival);
    }
}

fn metal_frame(id: u64, w: u64, h: u64) -> [[u8; 64]; 4] {
    let surface = 72 + id % 3;
    let mut events = [[0u8; 64]; 4];
    for (i, (code, args)) in [
        (output::PASS, [501, 502, 503, (w << 48) | (h << 32) | surface]),
        (output::SUBMIT, [surface, 0, 0, 0]),
        (output::DRAWABLE, [surface, id, id, 0]),
        (PRESENTED_FRAME, [id, 2, (100. + id as f64 / 100.).to_bits(), 0]),
    ].into_iter().enumerate() {
        let e = &mut events[i];
        e[..8].copy_from_slice(&(id * 10 + i as u64).to_le_bytes());
        for (field, arg) in e[8..40].chunks_exact_mut(8).zip(args) {
            field.copy_from_slice(&arg.to_le_bytes());
        }
        e[40..48].copy_from_slice(&17u64.to_le_bytes());
        e[48..52].copy_from_slice(&code.to_le_bytes());
    }
    events
}

#[test]
fn metal_output_belongs_to_presented_frames_in_this_window_only() {
    let mut frames = Frames::new(true, true);
    frames.select(Some(7));
    let mut trace = Trace::default();
    assert_eq!(frames.config(None)["tc"][0]["kdf2"].as_array().unwrap().len(), 3);
    assert!(!frames.tracks_output());
    assert_eq!(frames.config(Some(0.001))["tc"][0]["kdf2"][3], output::METAL);
    trace.feed(&mut frames, &header(), 0.).unwrap();
    let mut bytes = Vec::new();
    for id in 1..=200 {
        let (w, h) = if id <= 100 { (2122, 976) } else { (1792, 828) };
        let rows = metal_frame(id, w, h);
        bytes.extend_from_slice(&rows[0]);
        // A larger, unpresented render target must never win.
        let mut offscreen = metal_frame(id, 4096, 2048)[0];
        offscreen[32..36].fill(0);
        bytes.extend_from_slice(&offscreen);
        for e in &rows[1..] { bytes.extend_from_slice(e); }
    }
    for data in bytes.chunks(113) { trace.feed(&mut frames, data, 2.).unwrap(); }
    for (end, w, h) in [(101., 2122, 976), (102., 1792, 828)] {
        let row = frames.sample(2., Some(end));
        assert_eq!(row["gameOutputWidth"], w);
        assert_eq!(row["gameOutputHeight"], h);
        assert!((row["gameFPS"].as_f64().unwrap() - 100.).abs() < 0.001);
    }
    assert!(frames.sample(3., Some(103.))["gameOutputWidth"].is_null());
    for id in 201..=202 {
        for e in metal_frame(id, 1200, 900) { trace.event(&mut frames, &e, 3.); }
    }
    assert!(frames.sample(3., None)["gameOutputHeight"].is_null());
    let fallback = frames.fallback_config().unwrap();
    assert_eq!(fallback["tc"][0]["kdf2"], json!([0x31ca0000, 0x07000000, 0x07020000]));
    assert!(!frames.tracks_output() && frames.fallback_config().is_none());
    series(&mut frames, 7, 104., 60, 5.);
    assert_eq!(frames.sample(5., None)["gameFPS"], 60.);
}

#[test]
fn metal_rejects_cross_process_stale_missing_and_malformed_chains() {
    for scenario in 0..12 {
        let mut f = Frames::new(true, true);
        f.select(Some(7));
        let mut trace = Trace::default();
        trace.feed(&mut f, &header(), 0.).unwrap();
        f.config((scenario != 0).then_some(0.001));
        for id in 1..=6 {
            let mut rows = metal_frame(id, 2122, 976);
            match scenario {
                1 => rows[0][40] = 28, // other process
                2 => rows[0][32..36].fill(0),
                3 => rows[1][8] = 99,
                4 => rows[2][24] = 88,
                5 => rows[3][16] = 1,
                6 => rows[3][..8].copy_from_slice(&1000u64.to_le_bytes()),
                7 => rows[0][38..40].fill(0xff),
                8 => rows[0][36..38].fill(0),
                9 => rows[2][48..52].fill(0),
                _ => (),
            }
            for (i, row) in rows.iter().enumerate() {
                if i == 3 && scenario == 10 { f.select(Some(8)); f.select(Some(7)); }
                if i == 3 && scenario == 11 { f.reset_at(Some(99.)); }
                trace.event(&mut f, row, 1.);
            }
        }
        let row = f.sample(1., None);
        assert!(row["gameOutputWidth"].is_null(), "case {scenario}");
        if scenario < 10 { assert_eq!(row["gameIntervalsNS"].as_array().unwrap().len(), 5); }
    }
}

#[test]
fn v2_only_selected_game_counts_even_when_events_are_fragmented() {
    let mut frames = Frames::new(true, true);
    let mut trace = Trace::default();
    trace.feed(&mut frames, &header(), 10.).unwrap();
    assert!(
        frames.sample(10., None)["gameFPSStatus"]
            .as_str()
            .unwrap()
            .contains("打开所选应用")
    );
    frames.select(Some(7));
    for tid in [28, 999] {
        trace.feed(&mut frames, &event(tid, 99.0), 10.).unwrap();
    }
    assert_eq!(frames.sample(10., None)["gameIntervalsNS"], json!([]));
    let events: Vec<u8> = (0..=240)
        .flat_map(|i| event(if i % 2 == 0 { 17 } else { 28 }, 100. + f64::from(i) / 120.))
        .collect();
    for part in [&events[..101], &events[101..117], &events[117..]] {
        trace.feed(&mut frames, part, 12.).unwrap();
    }
    let sample = frames.sample(12., None);
    assert_eq!(sample["gameFPS"], 60.0);
    assert_eq!(sample["gameIntervalsNS"], json!(vec![16_666_667; 120]));
    frames.select(Some(8));
    trace.feed(&mut frames, &event(17, 103.), 13.).unwrap();
    assert!(frames.pending.is_empty());
}

#[test]
fn new_threads_stackshot_and_lost_events_change_segments() {
    let mut f = Frames::new(true, true);
    f.select(Some(7));
    let mut t = Trace::default();
    t.feed(&mut f, &header(), 0.).unwrap();
    let mut record = [0u8; 64];
    record[8..16].copy_from_slice(&42u64.to_le_bytes());
    record[16..24].copy_from_slice(&7u64.to_le_bytes());
    record[48..52].copy_from_slice(&0x07000004u32.to_le_bytes());
    t.feed(&mut f, &record, 1.).unwrap();
    t.feed(&mut f, &event(42, 1.), 1.).unwrap();
    let mut stack = Vec::new();
    let mut task = vec![0; 88];
    task[84..].copy_from_slice(&7u32.to_le_bytes());
    for (kind, id, body) in [
        (u32::from_le_bytes(STACKSHOT), 0u64, vec![]),
        (0x13, 1, 0x903u32.to_le_bytes().to_vec()),
        (0x905, 0, task),
        (0x13, 43, 0x904u32.to_le_bytes().to_vec()),
        (0x14, 43, vec![]),
        (0x14, 1, vec![]),
    ] {
        stack.extend(kind.to_le_bytes());
        stack.extend((body.len() as u32).to_le_bytes());
        stack.extend(id.to_le_bytes());
        stack.extend(body);
    }
    t.feed(&mut f, &stack, 1.).unwrap();
    t.feed(&mut f, &event(43, 1.01), 1.).unwrap();
    assert_eq!(f.sample(1., None)["gameIntervalsNS"], json!([10_000_000]));
    let start = f.segment;
    record[48..52].copy_from_slice(&0x07020008u32.to_le_bytes());
    t.feed(&mut f, &record, 2.).unwrap();
    assert_eq!(f.segment, start + 1);
    t.feed(&mut f, &event(42, 1.02), 2.).unwrap();
    assert_eq!(f.sample(2., None)["gameIntervalsNS"], json!([]));
    t.feed(&mut f, &header(), 3.).unwrap();
    assert_eq!(f.segment, start + 2);
    assert!(!t.threads.contains_key(&42));
}

#[test]
fn reject_unknown_layouts_and_truncated_headers() {
    let mut f = Frames::new(true, true);
    let mut t = Trace::default();
    assert!(t.feed(&mut f, &event(17, 0.), 0.).is_err());
    assert!(t.feed(&mut f, &header()[..292], 0.).is_err());
    let mut h = header();
    h[20] = 0;
    assert!(t.feed(&mut f, &h, 0.).is_err());
    assert!(supported("27.3.1") && supported("27.3"));
    assert!(!supported("27.30") && !supported("27.2"));
    let mut unsupported = Frames::new(false, true);
    unsupported.select(Some(72));
    assert!(unsupported.sample(0., None).get("gameFPS").is_none());
    f.fail();
    assert_eq!(f.sample(0., None)["gameFPSStatus"], "应用帧追踪不可用");
}

#[test]
fn compatible_layout_is_proven_per_pid_and_session_not_by_os_whitelist() {
    for version in ["16.6", "18.2", "26.4", "27.2", "27.4", "28.0", "35.15.1"] {
        let mut f = Frames::for_device(version, true, true, true);
        assert!(f.can_start() && f.probe);
        f.select(Some(7));
        let mut t = Trace::default();
        t.feed(&mut f, &header(), 1.).unwrap();
        for i in 1..=3 {
            let end = 100. + f64::from(i);
            for j in 1..=60 {
                let ts = end - 1. + f64::from(j) / 60.;
                t.feed(&mut f, &event(17, ts), end).unwrap();
                t.feed(&mut f, &event(28, ts + 0.004), end).unwrap();
            }
            f.observe_foreground(Some(end), true);
            let out = f.sample(end, Some(end));
            if i < 3 {
                assert!(out.get("gameFPS").is_none() && out.get("gameIntervalsNS").is_none());
            } else {
                assert_eq!(out["frameProbeVerified"], true);
                assert_eq!(out["gameIntervalsNS"].as_array().unwrap().len(), 59);
                assert!((out["gameFPS"].as_f64().unwrap() - 60.).abs() < 0.01);
            }
        }
        f.select(Some(8));
        assert!(!f.verified);
        series(&mut f, 8, 103., 60, 4.);
        f.observe_foreground(Some(104.), false);
        assert!(f.sample(4., Some(104.)).get("gameFPS").is_none());
    }
}

#[test]
fn compatible_probe_rejects_bad_clocks_unscoped_events_and_false_layouts() {
    for (version, clock, foreground) in [
        ("27.2", false, true), ("28.2", true, false), ("a.b", true, true),
        ("27.3.bad", true, true), ("", true, true), ("15.4", true, true)
    ] {
        assert!(!Frames::for_device(version, true, clock, foreground).can_start());
    }
    for (offset, hz) in [(20., 60), (-40., 60), (0., 2000)] {
        let mut f = Frames::for_device("28.0", true, true, true);
        f.select(Some(7));
        for i in 0..4 {
            let start = 100. + f64::from(i);
            series(&mut f, 7, start + offset, hz, start);
            f.observe_foreground(Some(start + 1.), true);
            assert!(f.sample(start, Some(start + 1.)).get("gameFPS").is_none());
        }
    }
}

#[test]
fn foreground_without_frames_offers_a_diagnostic_but_never_an_fps_value() {
    for version in ["27.3.1", "28.1"] {
        let mut f = Frames::for_device(version, true, true, true);
        f.select(Some(7));
        for n in 0..7 {
            let end = 100. + f64::from(n);
            f.observe_foreground(Some(end), true);
            let out = f.sample(end, Some(end));
            assert!(out.get("gameFPS").is_none());
            assert!(out.get("gameLowFPS").is_none());
            assert_eq!(out["gameFPSStatus"].as_str().unwrap().contains("Instruments"), n >= 5);
        }
        f.observe_foreground(Some(107.), false);
        let out = f.sample(107., Some(107.));
        assert!(!out["gameFPSStatus"].as_str().unwrap().contains("Instruments"));
    }
}

#[test]
fn backwards_device_time_revokes_a_proven_layout() {
    let mut f = Frames::for_device("28.0", true, true, true);
    f.select(Some(7));
    for i in 0..3 {
        let start = 100. + f64::from(i);
        series(&mut f, 7, start, 60, start);
        f.observe_foreground(Some(start + 1.), true);
        f.sample(start, Some(start + 1.));
    }
    assert!(f.verified);
    f.observe_foreground(Some(102.), true);
    assert!(!f.verified);
    assert!(f.sample(103., Some(102.)).get("gameFPS").is_none());
    assert!(f.window.is_empty() && f.pending.is_empty());
}

#[test]
fn wifi_burst_split_by_device_clock_once() {
    let mut f = Frames::new(true, true);
    f.select(Some(7));
    series(&mut f, 7, 100., 120, 200.);
    series(&mut f, 7, 101., 60, 200.);
    for invalid in [0., f64::NAN, f64::INFINITY, 101.5, 102.] {
        f.push(7, invalid, 200.);
    }
    let a = f.sample(200., Some(101.));
    let b = f.sample(200.036, Some(102.));
    assert_eq!(a["gameFPS"], 120.0);
    assert_eq!(a["gameIntervalsNS"], json!(vec![8_333_333; 120]));
    assert_eq!(b["gameFPS"], 60.0);
    assert_eq!(b["gameIntervalsNS"], json!(vec![16_666_667; 60]));
    let empty = f.sample(201., Some(103.));
    assert!(empty.get("gameFPS").is_none());
    assert_eq!(empty["gameIntervalsNS"], json!([]));
}

#[test]
fn reset_or_pid_change_drops_future_frames_and_incompatible_clock_falls_back() {
    let mut f = Frames::new(true, true);
    f.select(Some(7));
    series(&mut f, 7, 101., 120, 50.);
    assert!(f.sample(50., Some(100.)).get("gameFPS").is_none());
    f.select(Some(8));
    assert_eq!(f.sample(51., Some(102.))["gameIntervalsNS"], json!([]));
    series(&mut f, 8, 102., 120, 52.);
    f.clear();
    assert_eq!(f.sample(52., None)["gameIntervalsNS"], json!([]));
    for end in [None, Some(1.), Some(f64::NAN)] {
        f.clear();
        series(&mut f, 8, 30000., 60, 53.);
        let v = f.sample(53., end);
        assert_eq!(v["gameFPS"], 60.0);
        assert_eq!(v["gameIntervalsNS"].as_array().unwrap().len(), 60);
        assert!(f.sample(54., end).get("gameFPS").is_none());
    }
}

#[test]
fn stale_fps_is_not_replayed_and_idle_time_does_not_reduce_low() {
    let mut f = Frames::new(true, false);
    f.select(Some(23));
    series(&mut f, 23, 1., 60, 2.);
    assert!(f.sample(2., None).get("gameLowFPS").is_none());
    series(&mut f, 23, 2., 60, 3.);
    assert_eq!(f.sample(3., None)["gameFPS"], 60.0);
    for now in [4., 5., 6., 6.1] {
        let value = f.sample(now, None);
        assert!(value.get("gameFPS").is_none());
        assert!((value["gameLowFPS"].as_f64().unwrap() - 60.).abs() < 1e-9);
    }
    series(&mut f, 23, 12., 60, 13.);
    let value = f.sample(13., None);
    assert!((value["gameLowFPS"].as_f64().unwrap() - 60.).abs() < 1e-9);
    f.select(Some(42));
    assert!(f.sample(14., None).get("gameLowFPS").is_none());
}

#[test]
fn incremental_low_matches_sorted_slowest_percent_across_thresholds() {
    let mut low = Low::default();
    let mut all = Vec::new();
    for i in 1..=5001 {
        let seconds = if i % 173 == 0 {
            0.098
        } else {
            0.008 + f64::from((i * 893) % 2300) / 1e6
        };
        low.add(seconds);
        all.push(seconds);
        if i < 100 {
            assert!(low.fps().is_none());
        } else if i % 100 <= 1 || i % 100 == 99 {
            all.sort_by(|a, b| b.total_cmp(a));
            let k = all.len().div_ceil(100);
            let expected = k as f64 / all[..k].iter().sum::<f64>();
            assert!((low.fps().unwrap() - expected).abs() < 1e-9);
        }
    }
}

#[test]
fn delayed_lookup_keeps_real_stall_but_new_tunnel_does_not_bridge_it() {
    let mut frames = Frames::new(true, true);
    frames.select(Some(7));
    series(&mut frames, 7, 100., 120, 1.);
    frames.sample(1., Some(101.));
    frames.select(Some(7));
    frames.push(7, 101.706, 7.);
    frames.push(7, 101.716, 7.);
    let row = frames.sample(7., Some(102.));
    assert_eq!(row["gameIntervalsNS"], json!([706_000_000, 10_000_000]));
    assert!((35.9..36.2).contains(&row["gameFPS"].as_f64().unwrap()));
    let mut fresh = Frames::new(true, true);
    fresh.select(Some(7));
    fresh.push(7, 102.1, 0.1);
    fresh.push(7, 102.12, 0.1);
    let row = fresh.sample(0.1, Some(103.));
    assert_eq!(row["gameIntervalsNS"], json!([20_000_000]));
    assert!(row["gameFPS"].is_null());
}

#[test]
fn long_stall_needs_continuous_foreground_even_with_same_pid() {
    for missing in [false, true] {
        let mut frames = Frames::new(true, true);
        frames.select(Some(7));
        frames.observe_foreground(Some(99.), true);
        frames.push(7, 100., 1.);
        for i in 0..4 {
            let end = 100. + i as f64;
            frames.observe_foreground(Some(end), !(missing && i == 2));
            frames.sample(1. + i as f64, Some(end));
        }
        frames.push(7, 104., 5.);
        frames.observe_foreground(Some(104.), true);
        let row = frames.sample(5., Some(104.));
        let intervals = if missing { json!([]) } else { json!([4_000_000_000u64]) };
        assert_eq!(row["gameIntervalsNS"], intervals);
        assert_eq!(row["confirmedLongIntervals"].as_bool(), (!missing).then_some(true));
    }
}

#[test]
fn frame_batch_keeps_device_endpoints_and_local_breaks() {
    let mut f = Frames::new(true, true);
    f.select(Some(7));
    for time in [1., 1.016, 1.032, 5., 5.125] {
        f.push(7, time, 6.);
    }
    let sample = f.sample(6., Some(6.));
    assert_eq!(sample["batchVersion"], 1);
    assert_eq!(sample["frameCuts"], json!([2]));
    assert_eq!(sample["frameEndsNS"], json!([1016000000,1032000000,5125000000u64]));
    assert_eq!(sample["gameIntervalsNS"], json!([16000000,16000000,125000000]));
}
