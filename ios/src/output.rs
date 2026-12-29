//! Match the selected process's Metal output to its actual presentations.
//! Offscreen passes also have dimensions. Never infer a size from the biggest
//! pass, a screen mode, or a surface that was merely acquired.
use super::{long, word};
use std::collections::HashMap;

pub(super) const METAL: u32 = 0x85180000;
pub(super) const PASS: u32 = METAL | 0x64;
pub(super) const SUBMIT: u32 = 0x31ca0150;
pub(super) const DRAWABLE: u32 = 0x31ca0154;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) struct Size(pub u16, pub u16);

#[derive(Clone, Copy)]
struct Link {
    start: u64,
    size: Size,
}

// The surface pool normally contains a handful of IDs. Bound unfinished
// chains even when a trace is truncated or the app discards drawables.
#[derive(Default)]
struct Links(HashMap<u64, Link>);
impl Links {
    fn set(&mut self, id: u64, link: Option<Link>) {
        if id == 0 { return; }
        if let Some(link) = link {
            if self.0.len() >= 64 { self.0.clear(); }
            self.0.insert(id, link);
        } else {
            self.0.remove(&id);
        }
    }
}

#[derive(Default)]
pub(super) struct Output {
    tick: f64,
    passes: Links,
    submitted: Links,
    drawables: Links,
}

impl Output {
    pub fn new(tick: f64) -> Self {
        Self { tick, ..Default::default() }
    }

    pub fn clear(&mut self) {
        self.passes.0.clear();
        self.submitted.0.clear();
        self.drawables.0.clear();
    }

    pub fn record(&mut self, code: u32, row: &[u8]) {
        let stamp = long(row, 0);
        match code {
            PASS => {
                // The final argument is [width:16, height:16, IOSurfaceID:32].
                // A zero IOSurfaceID is common for intermediate render targets.
                let surface = word(row, 32) as u64;
                if surface == 0 { return; }
                let packed = word(row, 36);
                let size = Size((packed >> 16) as u16, packed as u16);
                let valid = (1..=16384).contains(&size.0) && (1..=16384).contains(&size.1);
                self.passes.set(surface, valid.then_some(Link { start: stamp, size }));
            }
            SUBMIT => {
                let surface = long(row, 8);
                let link = self.passes.0.remove(&surface).filter(|l| stamp >= l.start
                    && (stamp - l.start) as f64 * self.tick <= 0.1);
                self.submitted.set(surface, link);
            }
            DRAWABLE => {
                let surface = long(row, 8);
                let drawable = long(row, 16);
                let link = self.submitted.0.remove(&surface)
                    .filter(|l| stamp >= l.start && long(row, 24) == drawable);
                self.drawables.set(drawable, link);
            }
            _ => (),
        }
    }

    pub fn present(&mut self, row: &[u8]) -> Option<Size> {
        let link = self.drawables.0.remove(&long(row, 8))?;
        let age = long(row, 0).checked_sub(link.start)? as f64 * self.tick;
        (long(row, 16) == 2 && age <= 0.5).then_some(link.size)
    }
}
