//! apps/noodle: the grid/303 pattern payload.
//!
//! `PatternPayload` is the flat, app-free shape the pattern takes both in the project file's PTRN
//! chunk and across the boundary into `main.zig`. It lives here rather than in `main.zig` so that
//! `project_io.zig` can name it without importing the app: `main.zig` converts between it and
//! `PatternCommand` (`patternToPayload` / `payloadToPatternCommand`).
//!
//! Scope: only the contents of the pattern (on/lock/accent/slide/deg plus evolve). `rev`, the
//! revision counter, is not part of it — the app increments `pattern_rev` once on load and hands
//! it out, which keeps one revision-numbering path shared with every other pattern edit.

const std = @import("std");

// ── Generic flat packer for scalar Params (f32/bool/usize only; same shape as patch_io.zig(apps/synth)) ───

// ── grid/303 pattern (fixed layout, equivalent to PatternCommand's contents; rev not included) ───────────────────

/// Plain struct holding `PatternCommand`'s (apps/noodle/lofi.zig) contents in an app-independent form.
/// main.zig performs the conversion with `PatternCommand`.
pub const PatternPayload = struct {
    evolve: bool = true,
    kick_on: u16 = 0,
    kick_lock: bool = false,
    hat_on: u16 = 0,
    hat_lock: bool = false,
    clap_on: u16 = 0,
    clap_lock: bool = false,
    bass_on: u16 = 0,
    bass_accent: u16 = 0,
    bass_slide: u16 = 0,
    bass_lock: bool = false,
    bass_deg: [16]i8 = [_]i8{0} ** 16,
};
