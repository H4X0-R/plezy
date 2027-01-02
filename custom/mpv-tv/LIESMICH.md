# Eigener mpv-Kern für Fernseher und Handy

`android/app/src/main/jniLibs/*/libmpv.so` ist die libmpv aus
[edde746/mpv-build](https://github.com/edde746/mpv-build) (Commit
`a788e5899c3ca14189d3dadbc3377becc0d0b590`, AAR siehe `aar.txt`) plus
`bild-vor-ton.patch`, `untertitel-wechsel.patch`, `ton-wechsel.patch`,
`folge-voraus.patch` und `start-schneller.patch`. Alles andere (FFmpeg, libplayer, libc++) kommt weiter aus
dem AAR. Android mit x86_64 behält das Original. Das Handy
nutzt alles außer dem ersten und dem letzten: Deren Optionen bleiben dort auf `no`.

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

## Was `ton-wechsel.patch` macht

Dasselbe für die Tonspur: Die alte Sprache spielt weiter, die neue wird im
Hintergrund gelesen. Sobald 1,5 s davon da sind, schaltet der Player um. `aid`
und `track-list` nennen sofort die gewählte Spur. Wer währenddessen spult,
bekommt an der neuen Stelle gleich die neue Sprache; wer noch einmal umschaltet,
bricht das Lesen der vorigen ab. Ohne laufenden Ton (aus, Start, Ende der Datei)
wechselt es wie im Original. Im mpv-Protokoll: „preload track …“ und „switching
to the audio that was read in the background“.

Gemessen mit 20-Mbit/s-Film über 40 und 100 Mbit/s: 2,2 bis 3,6 s Standbild
vorher, jetzt keins; die neue Sprache kommt nach 6 und 1,6 s. Muss der Tonausgang
für ein anderes Format neu öffnen, fehlt rund eine halbe Sekunde Ton, am
Fernseher läuft das Bild dabei weiter (`audio-open-async`).

## Was `folge-voraus.patch` macht

Neuer Befehl `open-ahead <url> [close-video]`: Der Player öffnet die nächste Datei
schon, während die alte noch da ist. Mit `close-video` gibt die pausierte alte ihren
Decoder frei, auf den der neue sonst wartet. Ein `loadfile` mit derselben Adresse
macht mit beidem weiter; eine andere Adresse oder eine geänderte Demuxer-Option
verwirft das Vorbereitete, dann geht alles wie im Original. `open-ahead ""` nimmt es
zurück, das alte Video läuft weiter. Dazu schließt beim Wechsel ein eigener Thread die
alte Datei, darauf wartet die neue nicht mehr.

Die App schickt ihn beim Folgenwechsel gleich nach der Pause (`_openNextAhead`),
wenn der Anfang der nächsten Folge schon vorgelesen ist und vom selben Server kommt.
Im mpv-Protokoll: „Opening the next file ahead“, „Closing the video for the next
file“, „Using prefetched/prefetching URL“.

Geprüft unter Linux mit ASAN und TSAN, auch falsche, tote und hängende Adressen,
schnelles Hin und Her, Zurücknehmen und Beenden währenddessen.

## Was `start-schneller.patch` macht

Zwei neue Optionen, beide aus, solange die App sie nicht einschaltet
(`startPresets` in `lib/services/player_presets.dart`, nur Fernseher):

- `sub-open-async=yes`: Beim Start einer Datei richtet ein eigener Thread die
  Untertitel ein, erst wenn Bild und Ton laufen (spätestens 0,5 s nach dem Bild).
  Im Original wartet das Bild darauf, am Fire TV 20 bis 130 ms. Der Untertitel
  fehlt so lange. Im mpv-Protokoll: „subtitles set up beside the video“.
- `start-seek-early=yes`: Der Demuxer springt zur Fortsetzen-Stelle und liest dort
  schon, während die Decoder noch öffnen, statt danach. Nur mit `hr-seek=no`.

Geprüft unter Linux mit ASAN: gut 40 Starts mit zufälligem Spurwechsel, Spulen, Pause
und Dateiwechsel mittendrin. Nicht mit TSAN geprüft, das lief auf dem Rechner nicht.

## Was `start-bereit.patch` macht

Neue Option `start-standby=yes` (aus, gilt nur für die Datei, mit der sie kommt):
mpv öffnet die Datei, decodiert das erste Bild und wartet damit, ohne es zu zeigen und
ohne den Tonausgang zu öffnen. `start-standby=no` lässt sie los. `start-standby-ready`
sagt, ob das Bild da ist. Im mpv-Protokoll: „standing by with the first picture“.

Geprüft unter Linux: gut 100 Starts, auch sofort losgelassen oder verworfen, 28 davon
mit ASAN; vom Loslassen bis zum Bild rund 10 ms. Der Wechsel der Bildfläche dabei ist
nur am Gerät prüfbar.

Der PC hat `untertitel-wechsel`, `ton-wechsel` und `folge-voraus`, siehe `../mpv-windows/LIESMICH.md`.

## Neu bauen (bei neuem mpv-build-Stand)

Unter Linux mit NDK r29:

1. mpv-build auf dem Commit aus `mpv-build.lock.json` holen,
   `platforms/android/download.sh` ausführen.
2. In `platforms/android/deps/mpv`: `patch -p1 < bild-vor-ton.patch`,
   dann `untertitel-wechsel.patch`, `ton-wechsel.patch`, `folge-voraus.patch`,
   `start-schneller.patch` und `start-bereit.patch` genauso.
3. `platforms/android/build.sh --arch armv7l mpv` und `--arch arm64 mpv`
   (ohne `-n` mit allen Abhängigkeiten).
4. `llvm-strip --strip-unneeded` auf `prefix/<abi>/lib/libmpv.so`, Ergebnis nach
   `android/app/src/main/jniLibs/<abi>/`.
5. Den Namen des neuen AAR in `aar.txt` eintragen. Sonst schlägt
   `test/services/sound_opening_test.dart` fehl, denn alter Kern und neues AAR
   passen nicht sicher zusammen.

Lizenz wie mpv (GPL-2.0-or-later/LGPL-2.1-or-later); die Patches sind die
vollständige Änderung am Quelltext.
