# Piano

A piano keyboard to play on the screen, or from a MIDI instrument
connected by Bluetooth or USB: its keys light up as they are played, and
the sustain pedal and pitch bend work. An app for
[Dazzle](https://github.com/dazzleos/dazzle).

Record what you play and it is written down as sheet music, on a treble
and a bass staff, as it is played; Play plays it back. A take starts at
the bar after the one before, so a piece is built up take by take.

The notes written down can be changed: press one to pick it, then drag it
up and down to change its pitch or along to change when it is played
(the arrow keys move it too), make it longer or shorter, or remove it.
Notes are fitted to sixteenths at 100 beats a minute, so what is shown is
what is played; rests are not written, the space between notes shows
them.

Save (Ctrl+S) keeps the tune with your files as a MIDI file ("Tune
1.mid"), which other music programs open; Open lists the tunes saved
there, and New starts another. A tune opened again is the score as it
was. Piano opens the MIDI file it is given on the command line, too:

    dazzle-piano "/data/user/Tune 1.mid"

A tune from another program opens here as well, as far as the sheet can
show it: its notes are fitted to sixteenths and to the lengths the staff
has, and it is played at Piano's own beat.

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
