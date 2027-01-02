# Eigener mpv-Kern für Fernseher und Handy

`android/app/src/main/jniLibs/*/libmpv.so` ist die libmpv aus
[edde746/mpv-build](https://github.com/edde746/mpv-build) (Commit
`a788e5899c3ca14189d3dadbc3377becc0d0b590`, AAR siehe `aar.txt`) plus
`bild-vor-ton.patch` und `untertitel-wechsel.patch`. Alles andere (FFmpeg, libplayer, libc++) kommt weiter aus
dem AAR. Android mit x86_64 behält das Original. Das Handy
nutzt nur `untertitel-wechsel.patch`: `audio-open-async` bleibt dort auf `no`.

## Was `bild-vor-ton.patch` macht

Neue Option `audio-open-async`:

- `no` (Vorgabe): wie immer, das Bild wartet auf den Tonausgang.
- `yes`: Beim Start einer Datei öffnet und startet ein eigener Thread den
  Tonausgang, das Bild läuft derweil. Danach überspringt der Ton, was das Bild
  schon hinter sich hat, und setzt an der richtigen Stelle ein.
- `after-video`: ebenso, aber erst nach dem ersten Bild.

AC3 und E-AC3, unverändert durchgeleitet, gibt der Fernseher nach dem ersten
Schreiben noch eine Weile nicht aus. `ao_audiotrack.c` misst das bei jedem Start
(`AudioTrack_measureHold`), der nächste rechnet damit und überspringt so viel Ton
mehr. Für den ersten Start nach dem App-Öffnen gelten 450 ms, gemessen an einem
Fire TV Stick (AFTKRT).

Bleibt trotzdem ein Abstand, holt das Bild ihn nicht ruckartig auf, sondern läuft
höchstens 15 % langsamer oder schneller, bis beide zusammen sind. Spulen nach dem
Start, Pause und Spurwechsel laufen wie im Original.

Im mpv-Protokoll: „audio joins the video at …“ (ab da ist Ton da) und „video
follows the audio clock after …“ (ab da sind beide genau zusammen, dahinter der
größte Abstand bis dahin). Bei Dolby dazu „the first audio of a new track was heard
after … ms, expected … ms“.

## Was `untertitel-wechsel.patch` macht

Beim Wechsel auf einen anderen eingebetteten Untertitel wirft das Original den
ganzen Puffer weg, auch Bild und Ton, und liest ab 10 s vor der Stelle neu: Der
Film steht, bis das da ist. Mit dem Patch behalten Bild und Ton ihren Puffer und
laufen weiter. Im Hintergrund wird ab 4 s vor der Stelle neu gelesen; nur die
neuen Untertitel kommen dazu, was schon da ist, wird übersprungen. Bis dahin
fehlt kurz der Untertitel. Im mpv-Protokoll: „refresh seek to … (in the
background)“.

Gemessen mit 20-Mbit/s-Film über 40 Mbit/s: 7,2 s Standbild vorher, jetzt keins.
Ist der Puffer fast leer und die Leitung kaum schneller als der Film, puffert es
weiterhin, aber kürzer.

Der PC hat dieselbe Änderung, siehe `../mpv-windows/LIESMICH.md`.

## Neu bauen (bei neuem mpv-build-Stand)

Unter Linux mit NDK r29:

1. mpv-build auf dem Commit aus `mpv-build.lock.json` holen,
   `platforms/android/download.sh` ausführen.
2. In `platforms/android/deps/mpv`: `patch -p1 < bild-vor-ton.patch`,
   dann `patch -p1 < untertitel-wechsel.patch`.
3. `platforms/android/build.sh --arch armv7l mpv` und `--arch arm64 mpv`
   (ohne `-n` mit allen Abhängigkeiten).
4. `llvm-strip --strip-unneeded` auf `prefix/<abi>/lib/libmpv.so`, Ergebnis nach
   `android/app/src/main/jniLibs/<abi>/`.
5. Den Namen des neuen AAR in `aar.txt` eintragen. Sonst schlägt
   `test/services/sound_opening_test.dart` fehl, denn alter Kern und neues AAR
   passen nicht sicher zusammen.

Lizenz wie mpv (GPL-2.0-or-later/LGPL-2.1-or-later); die Patches sind die
vollständige Änderung am Quelltext.
