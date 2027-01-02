# Eigener mpv-Kern für den PC

`libmpv-windows-x86_64.zip` ist die libmpv aus
[edde746/mpv-build](https://github.com/edde746/mpv-build) (Commit
`a788e5899c3ca14189d3dadbc3377becc0d0b590`, wie in `mpv-build.lock.json`) plus
`../mpv-tv/untertitel-wechsel.patch`, `ton-wechsel.patch` (wie in `../mpv-tv`, nur
ohne die Zeile für `audio-open-async`) und `folge-voraus.patch` (gleicher Inhalt, auf
diesen Stand umgesetzt): Beim Wechsel von Untertitel und Sprache läuft
der Film weiter, und die nächste Folge wird schon geöffnet, während die alte schließt. Aufbau, Schnittstellen und FFmpeg-Umfang sind wie beim Original.
`windows/CMakeLists.txt` nimmt sie für x64, ARM64 behält das Original.

Gemessen unter Wine mit 20-Mbit/s-Film über 40 Mbit/s: Standbild beim Wechsel
6,7 s vorher, 0,05 s jetzt. Der neue Untertitel ist nach 3 bis 4 s da. Beim Wechsel der Sprache über 60 Mbit/s: 1,5 s
vorher, 0,05 s jetzt.

## Neu bauen (bei neuem mpv-build-Stand)

Unter Linux, auf 6 Kernen rund 4 Stunden (meist der Compiler):

1. mpv-build auf dem Commit aus `mpv-build.lock.json` holen, `git apply
   mpv-build.patch`, `untertitel-wechsel.patch` nach
   `patches/mpv/pool/9001-sub-refresh-in-background.patch` und `ton-wechsel.patch`
   nach `patches/mpv/pool/9002-switch-audio-in-background.patch` kopieren,
   `folge-voraus.patch` nach `patches/mpv/pool/9003-open-next-file-ahead.patch`.
2. Pakete wie in `.github/workflows/publish.yml` (Windows), dazu Python mit
   `meson`, `jinja2`, `mako`, `jsonschema` und `docutils`.
3. `platforms/windows/build.sh x86_64` (setzt nach einem Abbruch fort), dann
   `platforms/windows/package.sh x86_64`.
4. Das Zip aus `dist/release/` hierher, seine SHA-256 in `windows/CMakeLists.txt`.
