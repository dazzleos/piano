# Piano

A piano keyboard to play on the screen, or from a MIDI instrument
connected by Bluetooth or USB: its keys light up as they are played, and
the sustain pedal and pitch bend work. An app for
[Dazzle](https://github.com/dazzleos/dazzle).

Install it on Dazzle from Settings, Software.

## Building

Piano is built with Dazzle's modules and tools, through Dazzle's `addApp`
(see its `build.zig`): a commit of Dazzle's, as `build.zig.zon` pins it.
Zig is the version Dazzle's `scripts/zig` fetches:

    git clone https://github.com/dazzleos/dazzle ../dazzle
    ../dazzle/scripts/zig build test    # the tests, on this computer
    ../dazzle/scripts/zig build         # the program, and zig-out/apps

With changes of your own to Dazzle, build with that checkout instead:
`--fork=../dazzle`.
