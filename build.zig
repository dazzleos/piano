//! Piano, a keyboard to play on the screen or from a MIDI instrument and
//! to record as sheet music, for Dazzle: built with Dazzle's modules and tools (see Dazzle's build.zig,
//! `addApp`).
//!
//!     zig build         the program, and its archive and catalogue (zig-out/apps)
//!     zig build test    its tests, on this computer
//!
//! With a Dazzle (or kete) checkout of your own beside it:
//! `zig build --fork=../dazzle`.

const std = @import("std");
const dazzle = @import("dazzle");

pub fn build(b: *std.Build) void {
    _ = dazzle.addApp(b, .{
        .name = "dazzle-piano",
        .icon = .music_note,
        .title = "Piano",
        .description = "A keyboard to play, or to play from a MIDI instrument",
        .about = "A piano keyboard to play on the screen, or from a MIDI instrument connected by Bluetooth or USB: its keys light up as they are played, and the sustain pedal and pitch bend work. What you play is recorded as sheet music, to change note by note and to play back, and saved with your files as a MIDI file that other music programs open.",
        .handles = &.{ "audio/midi", "audio/x-midi" },
    });
}
