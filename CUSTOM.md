# Plezy Custom – persönlicher Fork

Dieser Branch (`custom`) enthält eigene Anpassungen gegenüber dem Original
[edde746/plezy](https://github.com/edde746/plezy). Der Branch `main` bleibt ein
unveränderter Spiegel des Originals.

## Untersammlungen (verschachtelte Sammlungen)

Eine Sammlung mit dem Label `parent:<Titel>` wird als Untersammlung der
Sammlung `<Titel>` (gleiche Bibliothek, Groß-/Kleinschreibung egal) behandelt:

- In der Sammlungsübersicht der Bibliothek wird sie **ausgeblendet**.
- In der übergeordneten Sammlung erscheint ein Abschnitt **„Sammlungen“** mit
  allen Untersammlungen. Reihenfolge in Film-Bibliotheken: Filme →
  Untersammlungen → Serien, in Serien-Bibliotheken: Serien → Filme →
  Untersammlungen.

## Gleichnamige Sammlungen anderer Bibliotheken

Gibt es in einer anderen Film- oder Serien-Bibliothek eine Sammlung mit genau
demselben Namen (Groß-/Kleinschreibung egal), wird deren Inhalt in der Sammlung
als eigener Abschnitt (Titel = Name der Bibliothek, z. B. „Serien“) unter den
eigenen Titeln angezeigt – in beide Richtungen.

Beispiel in Plex:

| Sammlung                 | Label            |
|--------------------------|------------------|
| Marvel                   | –                |
| Iron Man – Filmreihe     | `parent:Marvel`  |
| Avengers – Filmreihe     | `parent:Marvel`  |

In der normalen Filmliste („Durchsuchen“, ohne Filter) blendet die App
Untersammlungen ebenfalls aus. Dafür lädt sie in Bibliotheken mit
Untersammlungen die Liste einmal komplett und nimmt die Untersammlungen heraus,
damit Scrollen stimmt. Die Untersammlung in Plex auf **„Objekte ausblenden,
Sammlung anzeigen“** stellen – ihre Filme verschwinden dann hinter ihr.

Unter „Alle“ der übergeordneten Sammlung werden Titel, die in einer
Untersammlung stecken, ausgeblendet, damit nichts doppelt erscheint.

Code: `lib/services/sub_collections.dart`, Anpassungen in
`lib/screens/collection_detail_screen.dart` und
`lib/screens/libraries/tabs/library_collections_tab.dart`,
`lib/screens/libraries/tabs/library_browse_tab.dart` (`fetchPage`).

## Kachel-Untertitel

Unter Sammlungs-Kacheln steht zusätzlich, wie viele Untersammlungen und wie
viele Titel gleichnamiger Sammlungen anderer Bibliotheken dazugehören, z. B.
„22F + 2US + 2S“ (F = Filme, S = Serien, US = Untersammlungen). In
Serien-Bibliotheken ist die Reihenfolge „2S + 22F + 2US“. Titel, die in einer
Untersammlung stecken, zählen nicht mit; das wird im Hintergrund nachgeladen.

## Bewertung auf dem Cover

Oben links auf Filmen, Serien, Staffeln und Folgen steht eine eigene Note bis 10
(„★ 6.5“), auf Sammlungen die niedrigste bis höchste ihrer Titel, auch aus
Untersammlungen („★ 4.2–7.8“). Auf der Detailseite steht sie vor den anderen
Bewertungen, oben auf der Startseite statt der einzelnen Bewertung.

- **Staffeln** haben bei Plex keine Bewertung: Dort steht der Durchschnitt der
  Folgen, die eine haben. Auf der Serienseite steht sie hinter dem Namen der
  Staffel. Alle Staffeln einer Serie kommen aus einer Folgenliste
  (`fetchEpisodesInShort`), nicht eine nach der anderen.
- **Formel** (`lib/utils/cover_score.dart`): IMDb 40 % (unverändert),
  Popcornmeter 25 % (3 + 0,55 × Wert), TMDB 20 % (Wert − 0,5), Kritiker 15 %
  (3,5 + 0,5 × Wert). Fehlt eine Quelle, teilen sich die anderen ihren Anteil.
- **Herkunft** (`lib/services/cover_scores.dart`): Listen von Plex nennen nur
  ein bis zwei Bewertungen. Die sichtbaren Titel werden deshalb gebündelt (40
  je Anfrage) im Hintergrund nachgefragt, nie während ein Video startet. Die
  Noten liegen in `cover_scores.json` und gelten 7 Tage.
- **Gemeinsam für alle Geräte** (`custom/server/noten.py`, Port 8098,
  `/noten`): Beim Öffnen liest die App die eigenen Noten und die vom Heimserver,
  beides vor dem ersten Cover. Was ein Gerät abfragt, legt es dort ab. Einmal am
  Tag geht eines im Hintergrund alle Bibliotheken durch (`goRound`), damit auch
  Neues seine Note hat, bevor es jemand sieht; der Fernseher nur, wenn es 3 Tage
  kein anderes getan hat, unterwegs keines. Der Durchgang rechnet auch alle
  Sammlungen neu (ein neuer Film in einer Untersammlung ändert die Zahl der Titel
  in der äußeren nicht) und jede Staffel, deren Folgen inzwischen andere Noten
  haben. Gespeichert werden nur Nummern und
  Noten. Ohne Heimserver fragt jedes Gerät wie bisher selbst; darauf wartet es
  höchstens 1,2 s. Hat Plex nicht geantwortet, versucht es die App nach 1 min
  wieder.
- **Aussehen** (`lib/widgets/cover_pill.dart`): dunkle Pille mit grauem Rand,
  auch für den Gesehen-Haken und die Zahl der ungesehenen Folgen oben rechts.

## Filme und Serien statt „Mediatheken“

Jede Film- und Serien-Bibliothek ist ein eigener Punkt, links am PC und
Fernseher, unten am Handy (`lib/navigation/library_entries.dart`, Schalter
`librariesEntryEnabled`). Das Auswahlmenü neben dem Namen entfällt. Ausgeblendete
Bibliotheken fehlen dort; einblenden über „Mediatheken verwalten“.

## Hintergründe aus Radarr und Sonarr

Plex wählt Hintergründe selbst, oft schlechte, manchmal gar keinen. Die App
zeigt stattdessen den, den Radarr bzw. Sonarr als ersten führt.

- **Selbst gewählte bleiben:** Plex sperrt dann das Feld `art`. In Plex ändert
  sich nichts.
- **Liste:** `custom/server/hintergruende.py` fragt alle 15 min Radarr und Sonarr
  (nur lesend, Adresse und Schlüssel aus Bazarrs Einstellungen) und schreibt
  `hintergruende.json` (Kennung → Bildadresse) neben `version.json`.
- **App:** `lib/services/found_backgrounds.dart`. Titel auf dem Schirm werden
  gebündelt (40 je Anfrage) im Hintergrund geklärt, nie während ein Video
  startet. Das Ergebnis liegt auf dem Gerät (`backgrounds.json`) und gilt 30
  Tage (nicht in der Liste: 1 Stunde, gar keiner: 1 Tag) oder bis Plex einen
  anderen Hintergrund nennt. So lange fragt die App nichts.
- **Außer Haus** ist die Liste nicht erreichbar: Bekanntes bleibt, sonst
  entscheidet Plex. Hat ein Titel dort keinen, nimmt die App den ersten aus
  `/library/metadata/{id}/arts`.
- Das Bild lädt der Plex-Server, auch wenn es aus dem Internet kommt. Lädt es
  nicht, kommt das von Plex.
- Eingebunden über `lib/widgets/found_background_builder.dart` auf Startseite,
  Detailseite und Fernseher, auch hochkant am Handy. Folgen und Staffeln zeigen
  den der Serie. Ebenso die breiten Kacheln von Filmen und Serien
  (`media_card.dart`) und „Grafiken“: Vorschau und Häkchen stehen auf dem
  gezeigten Bild, auch wenn Plex ein anderes führt (`choiceFor`, `marked`).

## Serienseite am Fernseher: Staffeln oben, Folgen als Raster

Wie am Handy stehen die Staffeln nebeneinander über den Folgen, mit ihrer Note.
Beim Durchgehen wechseln die Folgen mit; bei gehaltener Taste erst bei der
Staffel, auf der man stehen bleibt. OK oder runter geht zu den Folgen, langes OK
öffnet das Menü der Staffel.

- **Weiter nach rechts:** Hinter der letzten Folge einer Zeile geht es mit der
  ersten der nächsten weiter (`_moveHub(1, slot: 0)`).
- **In allen Rastern gleich** (Sammlungen, Filme, Serien, Genres, Folgen):
  Runter führt immer erst in die nächste Zeile, notfalls auf ihre letzte Kachel
  (`gridIndexBelow`), hoch bleibt in der Spalte, in der man gerade steht. Rechts
  geht es am Zeilenende mit der nächsten Zeile weiter, links am Zeilenanfang mit
  dem Ende der vorigen (`MediaCardSliverPosition.left`/`right`). Nur bei Filmen
  und Serien führt links am Anfang in die Seitenleiste. Kein Raster überlässt das
  der Flutter-Suche: Sie nimmt alte Schritte zurück und springt dabei über
  Zeilen. Die Buchstaben rechts neben Filmen und Serien erreicht man über rechts
  vom letzten Knopf oben (Sortierung) oder vom letzten Titel.
- **Sammlungen am Fernseher** haben so viele Cover nebeneinander wie die
  Mediathek (`widthForColumnCount`) und die schmalen Ränder der Startseite
  (`gridHorizontalInset`). Pfeil und Titel bleiben beim Scrollen nicht stehen.
- **Tasten bei stillem Bild:** `InputModeTracker` fordert nach jeder Taste ein
  neues Bild an. Viele Sprünge laufen in `addPostFrameCallback`, und das allein
  löst keins aus; die Taste wirkte dann erst bei der nächsten.
- **Zeilen nie sperren, während etwas speichert:** Eine gesperrte Zeile verliert den
  Rahmen, und die nächste Taste springt irgendwohin. Stattdessen das OK ins Leere
  laufen lassen.
- **Runter aus der Kopfzeile** der Mediathek führt zu den Knöpfen für Filter und
  Sortierung, dann erst zu den Covern.
- **Zurück-Taste:** `maybePop()` wird am Fernseher abgelehnt (`canPop: false`).
  Eigene `onBack` müssen `_popMediaDetailIfBackNotSuppressed` nehmen.
- **Raster:** Jede Zeile ist ein eigener Hub von `TvBrowseRail`
  (`gridColumnsForHub`, `_tvDetailEpisodeRows`), dadurch bleiben Laden, Fokus und
  Vorlesen wie bisher.
- **Mehr Platz:** Unter der ersten Zeile rückt die Seite hoch (`restingHeight`,
  `onLifted`). Dann stehen oben nur Titel, Angaben und Text der Folge. Alles wird
  einmal gebaut und nur verschoben, damit es auf dem Stick flüssig bleibt.
- **Genres** stehen unter Jahr und Altersfreigabe, wenn Titel und zwei Zeilen
  Text trotzdem passen.

## Zur Sammlung hinzufügen: zuletzt verwendete oben

`lib/services/recent_collections.dart` sortiert die Auswahl: erst die
Sammlungen, zu denen zuletzt von diesem Gerät etwas hinzugefügt wurde (je
Profil, Server und Mediathek, bis zu 20), dann die zuletzt am Server
geänderten.

## Löschen nur in Plex

Auf dem Server löscht die App nichts mehr: Filme, Serien, Staffeln, Folgen,
Sammlungen, Playlists und der Papierkorb einer Bibliothek
(`serverDeletionEnabled` in `lib/utils/custom_fork.dart`). Downloads auf dem
Gerät lassen sich weiter löschen, und Titel aus einer Sammlung nehmen geht auch
noch. Das ⋮-Menü fragt den Server deshalb nicht mehr nach der Löscherlaubnis.

## Hochkant-Poster auf der Startseite

Reihen wie „Zuletzt hinzugefügt“ zeigen bei Serien das Serienposter statt des
breiten Episodenbilds (`homeRowPosterMode` in `lib/utils/custom_fork.dart`),
auch in „alle anzeigen“. „Weiterschauen“ behält das Episodenbild. Ein in
Erscheinungsbild → Episodenposter-Stil gewählter Posterstil hat Vorrang.

## Runterziehen zum Aktualisieren

In „Durchsuchen“ und auf Sammlungsseiten lädt Runterziehen alles neu
(inklusive Untersammlungen), ohne die App neu zu starten.

Das Aktualisieren-Symbol dreht sich, bis alles geladen ist, mindestens einmal
(`lib/widgets/refresh_spin.dart`): Startseite, Entdecken, Durchsuchen, Sammlungen
und Live-TV, am PC auch bei Strg+R. Am Handy steckt es in „Durchsuchen“ im
⋮-Menü; dort dreht es sich so lange anstelle der drei Punkte.

## Automatisch neu laden

Änderungen aus der App (bearbeiten, löschen, Sammlungen) meldet
`lib/services/content_changes.dart`; Startseite, Durchsuchen, Sammlungsseiten
und „alle anzeigen“ laden dann im Hintergrund neu, ohne Ladekreis und ohne die
Scrollposition zu verlieren. Dasselbe passiert beim Wechseln auf eine Seite
oder beim Zurückkommen (höchstens alle 5 s, auf dem Fernseher Startseite und
Durchsuchen alle 60 s).

## Sammlungen bearbeiten

Auf der Sammlungsseite (Stift-Symbol) und im Kontextmenü einer Sammlung lassen
sich Name, Sortiertitel, Beschreibung, Beschriftungen (Labels) und Bilder
direkt in Plezy ändern (Plex, Typ 18). Danach werden Untersammlungen neu
eingelesen.

## Fire TV: Autostart, Standby, Home-Taste (nur TV-Build)

Android hat zwei Flavors: `phone` und `tv` (gleiche App-ID, gleicher Schlüssel).
Nur `tv` enthält aus `android/app/src/tv/`:

- `TvLauncherService` (Bedienungshilfe): reagiert nur auf
  `com.amazon.tv.launcher.ui.HomeActivity_vNext` (Home-Taste) und auf
  `SCREEN_ON` (Standby) und holt Plezy nach vorne; liest keine Inhalte.
- `TvBootReceiver`: startet Plezy nach dem Hochfahren (einmal pro Boot).
- Kanal `plezy/tv_launcher` für Einstellungen → Fire TV.

- `TvScreenWatch` (Kanal `plezy/tv_screen`): meldet, ob am HDMI-Ausgang ein
  Fernseher hängt, und wann der Stick zuletzt im Standby war.

`src/phone/` enthält nur ein leeres `FlavorHooks`. Der Build prüft per
`aapt2`, dass die Handy-APK nichts davon enthält.

## Fernseher aus: Video pausiert (nur TV-Build)

- Meldet der HDMI-Ausgang 3 Sekunden lang keinen Fernseher, pausiert das Video
  (`TvGoneGuard`), auch wenn gerade noch die nächste Folge öffnet. Kommt er
  binnen 10 Sekunden zurück (z. B. weil er das Bildformat wechselt), läuft es
  weiter, sonst erst nach „Abspielen“. Auch der Countdown zur nächsten Folge
  wartet solange.
- Nach dem Standby bleibt das Video pausiert, wo es war, statt von selbst
  weiterzulaufen: Der Stick wacht auch auf, ohne dass der Fernseher an ist, und
  manche Fernseher melden ihr Ausschalten nicht. Wer nur kurz die App verlässt,
  bei dem läuft es wie bisher weiter.
- In einem Watch-Together-Raum schauen die anderen weiter.
- Als „weg“ gilt der Fernseher nur, wenn die App ihn vorher gesehen hat. Geräte
  ohne HDMI-Angaben verhalten sich also wie das Original.
- Im Startbericht steht unter „Fernseher“, was erkannt wurde, mit den letzten
  Ereignissen und Uhrzeiten.
- Beim Zurückkommen beginnt das Video am Keyframe vor der Stelle (schneller).
- Tests: `test/services/tv_screen_watch_test.dart`,
  `test/screens/video_player/tv_gone_player_test.dart`.

## Springendes Logo am Fernseher (nur TV-Build)

Steht das Bild 10 Minuten still, legt Toms Fernseher (Philips) sein Logo darüber
und lässt es dort, egal was man am Stick drückt. Abschalten lässt es sich nicht.
„Einschalten“ übers Heimnetz weckt ihn, setzt die 10 Minuten aber nicht zurück, auch
keine andere Taste (Tom hat `PowerOn`, `GreenColour` und Lautstärke getestet). Also
kommt das Signal genau dann, wenn das Logo fällig ist. Über HDMI darf eine App das
nicht senden:

- `TvAwake.kt` ruft ab 9:55 min nach der letzten Taste oder dem Ende der Wiedergabe
  (Pause, auch per Sprache) 50 s lang alle 5 s `POST /fernseher` auf Port 8098 auf,
  dann wieder alle 10 min, dazwischen einmal je Minute. Nicht während ein Video
  läuft und nicht, wenn der Fernseher aus ist.
- `startzeiten.py` ruft den Webhook in Home Assistant auf, dessen Adresse in
  `programme/fernseher.txt` steht (nur auf dem Server). Die Automation dort schickt
  `remote.send_command` mit `PowerOn`, aber nur, wenn der Fernseher an ist.
- Schalter: Einstellungen → Fire TV → „Logo vom Fernseher verhindern“, ab Werk aus.
  Nachteil: Der Schutz des Fernsehers gegen Einbrennen greift dann nicht.
- Im Startbericht steht unter „Fernseher“ einmal je Ruhezeit „Fernseher wach
  gehalten“ oder „Fernseher nicht erreicht“.
- Vorher probiert: Blenden nach Grau alle 4 Minuten (Build 83, half, war aber zu
  sehen), unmerkliches Vergrößern (Build 84 bis 88, half nicht).

## Windows: weißes Fenster mit FancyZones

Workaround im Windows-Runner (`windows/runner/flutter_window.cpp`): Kurz nach
dem Start und nach jeder Größenänderung in den ersten Sekunden wird die
Flutter-Ansicht um 1 Pixel verkleinert und wiederhergestellt, damit die Engine
nach dem Einrasten durch FancyZones ein neues Bild zeichnet
(edde746/plezy#1224, flutter/flutter#159630).

## Abgeschaltet

`lib/utils/custom_fork.dart`:
- **Companion-Fernbedienung** in allen Versionen aus (kein Knopf, keine
  Einstellung, kein Server).
- **Downloads** nur auf Handy/Tablet; auf Windows, Android TV / Fire TV und
  Apple TV ausgeblendet (Tab, Knöpfe, Menüs, Einstellungen).
- **Wiedergabelisten & Merkliste**: kein „Zu Wiedergabeliste hinzufügen“ und
  keine Merkliste mehr (Kontextmenü, Detailseite, Entdecken). Im Kontextmenü
  bleibt „Hinzufügen zu Sammlung“.
- **Mediatheken** zeigen nur noch „Durchsuchen“: keine Tabs Empfohlen,
  Sammlungen, Wiedergabelisten, Genres und keine Tab-Leiste mehr.
- **Einstellungen** (`extraSettingsEnabled`): Dienste, Download-Speicherort,
  Absturzberichte, Debug-Protokollierung, Sicherung und Über sind überall
  ausgeblendet. Ein noch eingeschaltetes Debug-Protokoll wird beim Start
  abgeschaltet.

- **Leistungsoverlay automatisch ausblenden** und **Videoplayer-Navigation**
  sind immer an und haben keinen Schalter mehr. Am PC spulen Pfeil links/rechts
  trotzdem immer, statt durch die Steuerung zu wandern.
- **Wiedergabeeinstellungen im Player** (`extraPlayerSettingsEnabled`): ohne
  Audioausgabe, Audiokanäle, Dateiinfo und Qualität. Audiokanäle und Qualität
  gibt es weiter in den Einstellungen der App. Hat ein Titel mehrere Dateien,
  bleibt „Version“ zur Auswahl. Die Audioausgabe erscheint nur noch, wenn früher
  eine andere als die automatische gewählt wurde, damit man zurück kann. Shader
  fehlen nur am Fernseher: Dort geht das Bild vom Decoder direkt auf den Schirm,
  ein Shader kann daran nichts ändern.

## Debug-Schalter

Einstellungen → Erweitert → „Debug“, derselbe Schalter steht in den
Player-Einstellungen (Pref `show_performance_overlay`). Beim Starten zeigt eine
Karte live jeden Schritt und seine Dauer, danach stehen die Werte als Abschnitt
„Start“ in der Leistungsanzeige; das Symbol daneben kopiert sie als Text (nicht
am Fernseher). Messpunkte: `PlaybackStartTrace`
(`lib/services/playback_start_trace.dart`).

Am Fernseher lässt sich nichts kopieren. Dort nimmt die Anzeige die ganze Breite
ein und zeigt weniger in größerer Schrift (`tv_debug_card.dart`), zum
Abfotografieren: links die Schritte ab 5 ms, rechts Build-Nummer, Vorwärm-Stand,
Datei, die drei längsten Pausen aus dem mpv-Protokoll (ab 20 ms) und Momente, in
denen die App stand (ab 30 ms).

Auf Android-Handys und -Tablets zeigen beide Anzeigen nur das Wichtigste
(`phone_debug_card.dart`): Startzeit (so groß wie die Dauer im Player), Ton,
Vorwärm-Stand, längster Schritt, Video und verworfene Bilder. Alles, was dort nicht mehr
steht, kommt mit in den kopierten Text („Werte beim Kopieren“).

Dazu stehen dort: Vorwärm-Stand beim Drücken auf Play (fertig, lief noch,
wartete, abgebrochen oder warum gar nicht, mit MB, Dauer, Server-Antwortzeiten
und Tempo), was davon aus dem Speicher kam und ab wo Plex übernahm, neu gebaute
Shader, Gerät, Startseite/Detailseite, Fenstergröße am PC, Netz
(`lib/services/start_circumstances.dart`), Beginn, Datei, Verbindung, externe
Untertitel, wann Bild und Ton da waren, Zeiten, in denen die App selbst die
Oberfläche baute, Puffer, Decoder und mpv-Version. Der kopierte Text
enthält zusätzlich das mpv-Protokoll bis kurz nach dem ersten Bild (nur wenn
gemessen wird; am Fernseher danach 3 s lang noch, was den Ton betrifft), ohne
Adressen und Token. mpv schreibt es selbst in eine
Datei im App-Cache (`log-file`), daher stimmen die Zeiten genau; Details stehen
nur rund um Pausen ab 8 ms drin. Die Datei wird nach dem Lesen gelöscht.

„Ton zu Bild“ sagt, wie weit beides nach mpvs eigener Rechnung 3 s nach dem
Start auseinander liegt und welcher Versatz eingestellt ist. Steht dort fast
nichts und es passt trotzdem nicht, entsteht die Verzögerung hinter mpv, im
Fernseher oder Receiver (bei durchgeleitetem Dolby rechnet mpv sie nicht mit).

**Startzeiten messen** (Einstellungen → Erweitert, Pref `measure_start_times`):
Steht vor der Uhrzeit im Player als „408 ms · 22:39“ und schickt alles an den
Server, auch wenn „Debug“ aus ist. War „Debug“ beim Update an, ist der Schalter
schon an.

**Startzeiten sammeln**: Ist „Startzeiten messen“ oder „Debug“ an, schickt jede
App den Text 4 s nach dem Start an `http://10.1.1.3:8098` (`lib/services/start_report_upload.dart`). Der
Container `plezy` (`custom/server/startzeiten.py`) schreibt die letzten 40 nach
`/appdata/plezy/startzeiten.txt`, einzeln liegen sie in `/appdata/plezy/startzeiten/`.
Seine Seite zeigt sie zum Kopieren und Herunterladen; am Handy und PC öffnet sie
auch Einstellungen → Erweitert → „Startzeiten“. Von unterwegs schreibt die App den
Text sofort über Plex in dessen Protokoll (`POST /log`, `PlexClient.writeToServerLog`),
gepackt in Zeilen „PLEZY1-…“; `custom/server/plexprotokoll.py` setzt sie wieder
zusammen (braucht das Protokoll unter `/plex-logs`, siehe `docker-compose.yml`).
Das darf nur der Besitzer, darum holt sich die App für das angemeldete Konto den
Zugang zu diesem Server, egal welches Profil schaut. Gehört der Server dem Konto
nicht (Freunde), bleibt es beim Warten. **Nie einen Zugang in die App einbauen**, sie ist
öffentlich. Geht beides nicht, warten bis zu 20 Texte auf den nächsten Start.
Jeder Bericht trägt einen Schlüssel aus Gerät und Video (Prüfsumme); unter `/dauer`
bekommen die Serveraufgaben daraus die Startzeit laufender Videos (`start_times.dart`). „Daten erst nach …“ hinter
„Vorgewärmt“ heißt: Plex hat sofort geantwortet, kam aber so lange nicht an die
Datei (schlafende oder beschäftigte Festplatte). „Freier Speicher“ steht nur am
Fernseher.

## Schneller Videostart

- **Shader-Cache (Windows)**: `gpu-shader-cache-dir` zeigt auf
  `mpv_shader_cache` im App-Cache-Ordner. libmpv läuft ohne eigenen
  Konfigurationsordner und hätte sonst keinen Cache. Eine Zeile in der eigenen
  mpv-Konfiguration hat Vorrang.
- **Fortsetzen ab Keyframe (mpv)**: Der erste Start mit gespeicherter Position
  bekommt `hr-seek=no` als Datei-Option (`startAtKeyframe`) und beginnt damit
  ein paar Sekunden früher, statt bis zur Stelle unsichtbar zu dekodieren. Nach
  dem ersten Bild steht `hr-seek` wieder auf `default`. Nicht bei Tonspur-,
  Untertitel- oder Qualitätswechsel, Watch Together, ausdrücklich verlangter
  Position, ExoPlayer oder eigener `hr-seek`-Zeile.
- **mpv-build-Stand** (`mpv-build.lock.json`, a788e58 vom 21.12.2026): weiter
  mpv 0.41.0 und FFmpeg 8.0.1, aber mit den Start-Patches von edde746. Eine MKV
  braucht beim Öffnen eine Verbindung statt drei, und Sprünge behalten sie.
  Ändern oder zurücksetzen mit `scripts/set_native_revision.sh <Commit>`; das
  Original steht auf 6dbda06021b128b7adc30161bf7870977e575135. Ab 23.12.2026
  baut mpv-build auf mpv 0.42-dev und FFmpeg 8.0.4. Bei jedem Wechsel muss auch
  der Kern des Fernsehers neu gebaut werden (`custom/mpv-tv/LIESMICH.md`).
- **Öffnen in einem Rutsch (mpv)**: `player_native.dart` schickt Header,
  Startposition und `loadfile` direkt hintereinander, statt auf jede Antwort zu
  warten. Baut die App gerade die Player-Seite, kostete das bis zu 80 ms.
- **Player vorladen (Android)**: Beim ersten Vorwärmen lädt `warmUpPlayer`
  (`PlezyActivity.kt`) libmpv, FFmpeg und die Codec-Liste, öffnet einmal einen
  Tonausgang und startet kurz einen HEVC-Decoder, sonst wartet der erste Start
  nach dem App-Öffnen darauf.
- **Start aus dem Speicher (mpv, alle Geräte)**: Was das Vorwärmen liest, bleibt
  in der App (`lib/services/start_cache.dart`). Beim Abspielen bekommt mpv eine
  Adresse auf `127.0.0.1` mit zufälligem Geheimnis im Pfad: Vorhandene Teile
  kommen von dort, alles andere leitet ein 307 zu Plex um, mit dem mpv danach
  direkt weiterredet. Der Film läuft also nicht durch die App. Speichergrenze:
  Fernseher 48 MB, Handy 112 MB, sonst 256 MB, die ältesten Titel fallen zuerst
  weg. Scheitert ein Start, geht der nächste Versuch direkt zu Plex. Nicht bei
  Downloads, Transcoding, Live-TV und ExoPlayer.
  Liest das Vorwärmen beim Klick gerade diesen Titel, hört es nicht auf, sondern
  liest für den Player weiter (`handOver`), über die schon offene Verbindung:
  Er bekommt die Daten, während sie ankommen. Sonst reichte das Angefangene oft
  nicht für das erste 4K-Bild, und eine neue Verbindung zu Plex kostete am
  Fernseher 0,3 s. Will der Player eine andere Stelle, fragt er 3 s lang nichts
  oder kommt 4 s lang nichts an, endet es und er geht zu Plex. Im
  Player-Protokoll: „… geliefert, … davon kommen noch“.
  Lesen und Ausliefern laufen in einem eigenen Isolate
  (`lib/services/start_cache_worker.dart`), damit sie die Oberfläche nicht
  aufhalten; unter Windows im Haupt-Isolate, weil WinHTTP dorthin zurückruft.
  Wer wieder gebraucht wird (Seite geöffnet, abgespielt), rückt ans Ende der
  Reihe und wird nicht von einem Trailer verdrängt. Fehlt etwas, steht im
  Bericht, ob die Datei verdrängt oder nie gelesen wurde.
  Läuft an der Einstiegsstelle gerade ein Untertitel aus der Datei, springt mpv
  bis zu 10 s weiter zurück; `MkvHead.locate` rechnet das genauso nach
  (`readFrom`). Öffnet man das Menü einer angefangenen Folge, wird auch ihr
  Anfang gelesen (`PlaybackPrewarmer.menuOpened`).
  Tests: `test/services/start_cache_test.dart`, `test/utils/mkv_cues_test.dart`.
- **Player auf Vorrat (Windows)**: `lib/services/spare_player.dart` hält einen
  Player bereit, dessen Bildausgabe (Direct3D, Fenster) schon steht
  (`force-window=yes` im unsichtbaren Videofenster). Nach dem Vorwärmen spielt
  er den Filmanfang einmal unsichtbar und ohne Ton aus dem Speicher an
  („Generalprobe“, je Player einmal pro Bildart), damit Shader, Grafiktreiber
  und Decoder warm sind. Die Player-Seite holt ihn mit `take()`. Nach einem
  Fehlstart gibt es bis zum nächsten App-Start keinen mehr, ebenso bei eigenen
  mpv-Zeilen zu `vo`, `gpu-…`, `d3d11-…`; nach dem Ruhezustand wird er neu
  gemacht. Abschalten: `force-window=no` in die eigene mpv-Konfiguration.
- **Nächste Folge vorladen (alle Geräte)**: Während ein Video läuft, liest
  `_prewarmNextEpisode` (`parts/episode_queue.dart`) den Anfang des nächsten,
  sobald 15 s gepuffert sind, spätestens nach 50 s. Gelesen wird die Version,
  die der Wechsel nehmen wird. Nicht bei Mobilfunk, Downloads und Transcoding.
  Was Plex zur Datei gesagt hat, gilt dafür einmalig 3 Stunden statt 5 Minuten
  (`acceptOlderPlaybackData`), außer die App folgt der Spurwahl des Servers.
  Beim Wechsel wartet ein Original auch nicht mehr auf die Antwort zum Stopp
  der alten Folge; ein Transcode schon, sonst beendet Plex den neuen mit.
- **Nächste Folge vorab öffnen (alle Geräte mit eigenem mpv-Kern)**: Gleich nach
  der Pause sagt `_openNextAhead` dem Player die Adresse der nächsten Folge
  (`NextFilePlayer`, Befehl `open-ahead`, `custom/mpv-tv/folge-voraus.patch`). Er
  öffnet sie, während die App noch Angaben holt, und gibt den Decoder der alten
  frei. Nur wenn sie vorgelesen ist, als Original läuft und vom selben Server
  kommt. Klappt der Wechsel nicht, nimmt `_closeNextAhead` es zurück. Im
  Startbericht: „Nächste Datei vorab“.
- **Player auf Vorrat (Fernseher, mpv)**: Derselbe `SparePlayer` startet mpv
  dort 0,4 s nach dem ersten Vorwärmen und nach jedem Video neu, ohne Generalprobe. Die
  Ansichten bleiben unsichtbar (`visibility: hidden` bei `initialize`), damit
  keine Bildfläche umsonst entsteht. Passt er nicht mehr (Hardware-Decoder,
  Debug-Protokoll, Untertitel-Auflösung, ExoPlayer), macht die Player-Seite
  einen eigenen. Erst nach zwei Fehlstarts in Folge gibt es bis zum App-Neustart
  keinen mehr: Antwortet nur Plex nicht, kann er nichts dafür.
- **Einrichten in einem Rutsch (Fernseher, mpv)**: `relaysWrites`
  (`player_native.dart`) schickt die rund 25 Einstellungen, ohne auf jede
  Antwort zu warten; eine abgelehnte steht im Protokoll. Die Bildfläche entsteht
  schon währenddessen und mit `video-size-hint` gleich in der Größe des Bildes.
  Sonst ändert Android sie unter dem ersten Bild und hält dabei die App auf.
- **Vorab eingestellt (Fernseher, mpv)**: Der Player auf Vorrat bekommt die immer
  gleichen Einstellungen (Untertitel, Lautstärke, Decoder, Verbindung, Dolby
  Vision, durchgeleiteter Ton) schon beim Warten
  (`lib/services/player_presets.dart`). Die Player-Seite schreibt weiter alle,
  `setProperty` lässt nur aus, was denselben Wert schon hat. Fehlt dort eine
  Zeile, kostet das nur Zeit. „Vorab eingestellt“ im Starttext sagt, wie viele
  das waren. Vorher hielten sie mpv nach dem Klick rund 0,1 s auf.
- **Header mit der Datei (Fernseher, mpv)**: Statt rund zehn einzelner Befehle
  gehen sie als Option mit `loadfile` hinaus, die Startstelle ebenso. Hat ein Player das einmal getan,
  bleibt er dabei: mpv stellt am Ende der Datei die alte Liste wieder her und
  löscht damit, was für die nächste schon eingetragen war. Im Starttext werden
  sie ausgeblendet, denn sie enthalten das Token.
- **Erst öffnen, dann aufbauen (Fernseher, mpv)**: Die Bedienelemente entstehen
  erst, wenn die Datei geöffnet wird (`_showPlayerOnTv`); Mediensteuerung,
  Vollbild und Wachhalten kommen nach dem ersten Bild. Beides hält sonst die App
  auf, die das Bild zeigen muss.
- **Früh vom Bild erfahren (Fernseher, mpv)**: `dwidth` kommt dort erst, wenn mpv
  den Tonausgang gestartet hat, 110 ms nach dem Bild. `picture-watch` lässt den
  Android-Teil stattdessen auf mpvs Protokollzeile zum ersten Bild achten
  (`watchForPicture` in `MpvPlayerCore.kt`) und sie als `picture-shown` melden.
- **Bild zuerst, Ton dazu (Fernseher, mpv)**: Den Tonausgang zu öffnen und zu
  starten hält mpv am Fernseher 0,05 bis 1 s auf, so lange fehlte oder stand das
  Bild. Der Fernseher-Build hat deshalb einen eigenen mpv-Kern
  (`custom/mpv-tv/LIESMICH.md`) mit der Option `audio-open-async`: Das Bild läuft
  sofort, der Ton setzt danach an der richtigen Stelle ein. `soundOpening`
  (`lib/services/sound_opening.dart`) wählt je Datei: bei 4K und HDR öffnet der
  Ausgang erst nach dem ersten Bild, sonst gleichzeitig, bei Live-TV wie früher.
  Abschalten: Einstellungen → Fire TV → „Bild zuerst, Ton dazu“ (Pref
  `picture_before_sound`) oder eine eigene mpv-Zeile. „Ton bereit nach“ im
  Starttext ist dann der Moment, ab dem Ton läuft.
  AC3 und E-AC3 gibt der Fire TV erst rund 0,45 s nach dem Einsetzen aus. Der
  Kern überspringt so viel Ton mehr, damit er dann zum Bild passt, misst jeden
  Start nach und rechnet beim nächsten mit dem gemessenen Wert. Im Protokoll:
  „the first audio … was heard after … ms, expected … ms“.
- **4K-HDR-Bild vorab (Fernseher)**: Der Decoder besorgt sich den Speicher für
  4K-HDR-Bilder erst, wenn er eines sieht. Beim ersten Film nach dem App-Öffnen
  dauerte das 1,6 s statt 0,2 s. `PictureWarmUp.kt` (nur im Fernseher-Build)
  dekodiert deshalb nach dem Vorladen vier winzige schwarze Bilder
  (`res/raw/warm_up_picture.h265`, 2 KB) und zeigt sie nicht. Startet ein Video,
  bricht das sofort ab (`videoStarts`), und das Video wartet, bis der Decoder
  wieder frei ist. Frühestens nach 30 Minuten noch einmal, nie neben einem Video.
  Im Starttext unter „Player vorgeladen“: „4K-Bild … ms vor … min“.
- **Untertitel in den laufenden Film (mpv)**: Ein im Player heruntergeladener
  Untertitel startet den Film nicht mehr neu (das dauerte 1,9 s). Die App holt
  die Datei selbst (`lib/services/added_subtitle_file.dart`, Ordner
  `added_subtitles` im App-Cache) und gibt sie mit `sub-add` dem laufenden Player
  (`RunningSubtitlePlayer`, `_addSubtitleToRunningVideo`). In der Spurliste steht
  sie unter ihrer Plex-Adresse, damit die Auswahl sie wie jede andere findet.
  Klappt es nicht, wird wie im Original neu geöffnet; ebenso bei ExoPlayer,
  umgewandelten Filmen und heruntergeladenen Kopien. Nach der neuen Datei fragt
  die App Plex jetzt zuerst nach 0,5 s statt nach 2 s.
- **Dolby-Ausgang vorwärmen (Fernseher)**: Den Ausgang für durchgeleitetes AC3
  zu öffnen dauerte auf einem Fire TV beim ersten Mal 460 ms, und mpv zeigt
  solange kein Bild. `warmUpPlayer` öffnet ihn beim App-Start zweimal kurz und
  misst dabei („Dolby 1. Mal/2. Mal“). Ein Video wartet, bis das vorbei ist, weil
  es nur einen solchen Ausgang gibt.
- **Bild vor Ton**: Das Bild erscheint, sobald mpv die Bildgröße meldet
  (`dwidth`, kommt genau mit dem ersten Bild), nicht erst mit
  `playback-restart`, wenn auch der Ton gefüllt ist (`_revealPicture`). Als
  gestartet gilt das Video erst dann; fällt der Ton aus, kommt also weiter die
  Fehlermeldung. Ambiente-Licht kommt einen Moment nach dem Bild dazu.
- **Tonspur beim Öffnen**: `expectedAudioTrackNumber`
  (`lib/services/playback_track_preview.dart`) sagt voraus, welche Spur die
  Auswahl nehmen wird, und gibt sie `loadfile` als `aid` mit. Sonst startet mpv
  mit der Standardspur und richtet den Ton zweimal ein. Fehlt die Spur in der
  Datei, wählt mpv nach dem ersten Bild selbst.
- **Erstes 4K-Bild ohne das zweite (Fernseher)**: mpv hält das erste Bild zurück,
  bis auch das zweite decodiert ist, auf einem Fire TV oft 80 ms. Bei 4K und HDR
  (`after-video`) geht die Datei deshalb mit `video-latency-hacks=yes` auf
  (`firstPictureGoesAlone`), nach dem ersten Bild schaltet die App es ab. mpv
  meldet das Bild dann nur mit „playback restart complete“.
- **Untertitel beim Öffnen**: `expectedSubtitleTrackNumber` (gleiche Datei) gibt
  den gewählten Untertitel aus der Datei als `sid` mit. Erst danach gewählt,
  springt mpv 11 s zurück und liest dort noch einmal, außerhalb des
  Vorgewärmten; das Video begann dadurch 5 bis 13 s zu früh. Liegt die Zahl
  falsch, berichtigt `TrackManager` sie wie bisher.
- **Untertitel nach dem ersten Bild (mpv, Plex)**: Textdateien neben dem Video
  bekommt erst der laufende Player (`_addLateSubtitles`), am Fernseher 0,3 s nach
  dem Bild, damit der Ton vorgeht. Öffnen und Wählen hielt einen Fernseher sonst
  bis 150 ms auf. Was nicht vorgeladen ist, holt die App während des Öffnens.
  Nur, wenn die Tonspur schon feststeht, sonst wie bisher beim Öffnen. Im
  Starttext: „1 von 1, 1 nach dem ersten Bild“, „Untertitel nachgeladen“.
- **Untertitel aus der Datei nach dem ersten Bild, früher springen (Fernseher)**:
  `startPresets` (`lib/services/player_presets.dart`) schaltet `sub-open-async` und
  `start-seek-early` des eigenen Kerns ein, siehe `custom/mpv-tv/LIESMICH.md`.
- **Film steht bereit (Fernseher, mpv)**: Ist der markierte Film vorgelesen (Detailseite,
  Kachel im Fokus, sonst die erste von „Weiterschauen“), öffnet ihn der Player auf
  Vorrat bis zum ersten Bild (`SparePlayer.standBy`, `PlayerNative.standBy`), unsichtbar
  auf einer Ersatzfläche und ohne Tonausgang. Der Decoder brauchte für sein erstes Bild
  sonst bis 400 ms nach dem Druck. Beim Druck vergleicht `open` Adresse, Stelle, Tonspur
  und Untertitel: Stimmt alles, zieht der Decoder auf den Bildschirm um und der Film
  läuft los. Sonst wird er wie bisher geöffnet, ebenso wenn nach 2 s kein Bild kommt.
  Bleibt aus bei eigenen mpv-Zeilen, Bildraten-Anpassung und unter 400 MB freiem Speicher;
  nach zwei langsamen Starts bis zum App-Neustart. Endet nach 10 Minuten, im Hintergrund,
  bei Speichermangel und mit anderem Fokus. Schalter: Fire TV → „Film vorab bereithalten“.
  Im Starttext: „Film stand bereit“.
- **mpv-Skripte aus (Windows, Linux)**: Konsole, Statistik und Menüs von mpv
  werden nicht mehr geladen (`shared/mpv/mpv_player_common.h`), wie auf Android.
- **Vorwärmen (alle Geräte)**: `lib/services/playback_prewarmer.dart` liest die
  Teile der Datei, die der Start braucht: den Kopf (512 KB, bei H.264 4 MB,
  weil mpv dort zuerst ein Bild sucht), Index, Kapitel und Tags am Ende (bis
  8 MB) und 2,5 s Film nach der mittleren Bitrate (4 bis 20 MB, Fernseher 3 bis
  10 MB), von vorn oder ab dem Keyframe der Fortsetzen-Stelle. Bricht es ab,
  zählt, was schon da ist. Index: `lib/utils/mkv_cues.dart`, Lesen:
  `lib/services/media_file_warmer.dart`.
  - MP4/MOV (`lib/utils/mp4_index.dart`): der ganze Index (`moov`, bis 16 MB,
    vor oder hinter dem Video), was hinter dem Video steht, Kapiteltitel und
    Untertitelzeilen aus dem Videoteil und 2,5 s Film ab dem Keyframe, aus dem
    Index genau berechnet, mindestens so viel wie bei MKV. FFmpeg überspringt
    in MP4 Lücken bis 8 MB nicht, sondern liest sie mit; vor der Stelle werden
    sie deshalb gefüllt.
  - Andere Dateien und MP4 aus Fragmenten (`moof`): nur das Ende (4 MB) und der
    Anfang, die Fortsetzen-Stelle entfällt.
  - Tests: `test/utils/mp4_index_test.dart`,
    `test/services/media_file_warmer_test.dart`.
  - Detailseite: der Titel, den „Abspielen“ starten würde, sobald die Seite ihn
    vom Server kennt (`_prewarmPlayTarget`), beim Wechsel der Folge danach über
    die Suche hinter der Ton-/Untertitelzeile neben den Knöpfen; wo die Zeile
    keinen Platz hat (Handy), stößt `_lookUpPlaybackTarget` sie an.
  - Fernseher: jeder Film und jede Folge, auf deren Kachel der Fokus 500 ms
    ruht (`focusOn`), auf der Startseite, unter „Empfohlen“ und in allen
    Rastern. Öffnet sich danach die Detailseite, liest sie dort weiter, statt
    neu anzufangen.
  - Startseite, sobald sie geladen ist (Fernseher: der erste Titel schon, sobald
    er bekannt ist): nacheinander die ersten 5 Titel in „Weiterschauen“.
    Fernseher und PC: Die Karte, die 500 ms Fokus hat (am PC auch unter der
    Maus), kommt sofort dran; der dafür unterbrochene Titel gleich danach.
  - Folgenliste der Detailseite: die Folge, auf der Maus oder Fokus 200 ms ruhen
    (`onAttention` in `episode_card.dart`, `_prewarmEpisode`).
  - Untertiteldateien neben dem Video holt es gleich mit
    (`lib/services/start_subtitles.dart`, Ordner `start_subtitles` im App-Cache,
    gelten 30 Minuten). mpv öffnet sie sonst nacheinander vor dem Start, je 50 ms,
    beim ersten Auto-Sync 0,5 s. mpv bekommt den Pfad (`subtitleCopies` in
    `player_native.dart`), die Spur behält ihre Plex-Adresse. Im Starttext:
    „Untertitel vorgeladen: 2 von 2“.
  - Was Plex zur Datei sagte, gilt beim Start eines vorgewärmten Titels 30 statt
    5 Minuten (`acceptAnswerFor`), außer die App folgt der Spurwahl des Servers.
    Kommt die Karte wieder in den Fokus, fragt die App nach 2 Minuten neu
    (Fernseher: 4). Ist die Antwort älter (bis 12 Stunden), fragt der Start Plex,
    wartet aber höchstens 1 s und nimmt sonst die alte
    (`acceptOlderPlaybackDataWhenSlow`); mit schlafenden Platten brauchte Plex
    9 s. Im Starttext: „Plex antwortet nicht“.
  - Bricht Plex eine Antwort mittendrin ab (kam vor, während ein Video lief), liest
    es nach kurzer Pause dort weiter, höchstens dreimal. Im Starttext:
    „…-mal abgerissen“.
  - Nur Plex und Originalqualität, im Heimnetz und von außen über WLAN oder Kabel,
    nicht über Mobilfunk oder das Plex-Relay, nicht bei Downloads. Fällt von außen
    das WLAN weg, hört es sofort auf. Ein Handy-Hotspot zählt als WLAN. Dieselbe Datei frühestens nach 30 Minuten wieder, außer Datei
    oder Fortsetzen-Stelle haben sich geändert.
  - Trailer: Sobald die Detailseite die Extras kennt, liest sie nach allem anderen
    den Anfang des Trailers hinter dem Knopf (`addTrailer`). Er kommt vom Anbieter
    im Internet, allein der Weg dorthin kostet eine Sekunde.
  - Beim Verlassen der Seite und beim Start eines anderen Videos bricht es sofort
    ab.
- **Trailer am Fernseher ohne Internet**: Plex hat die Trailer nicht selbst und
  schickt den Player zum Anbieter (`video.internetvideoarchive.net`, von dort
  weiter zu wechselnden Adressen). Der Fire TV darf nicht ins Internet, also
  fragt die App Plex nach der Adresse (`lib/services/home_trailer.dart`) und
  spielt sie über den Heimserver: `custom/server/trailer.py`, läuft in
  `startzeiten.py` mit (Port 8098, `/trailer/iva/<Adresse in Base64>`). Es holt
  nur, was gerade gebraucht wird, und speichert nichts. Angenommen werden nur
  Adressen des Anbieters; Adresse und Token von Plex gehen nicht hin. Handy und
  PC holen Trailer weiter selbst. Im Starttext: „Trailer: über den Heimserver“.
- **Starts ohne Bild**: Wer nach 5 s oder später aufgibt, dessen Start geht auch
  an die Startzeiten („Start fehlgeschlagen“), samt Player-Protokoll.

Derselbe Kern wechselt den Untertitel, ohne dass der Film steht: Er liest die neuen
im Hintergrund nach, bis dahin fehlt kurz der Untertitel. Bei der Sprache ebenso: Die
alte läuft weiter, bis von der neuen genug da ist. Das Handy hat denselben
Kern, der PC einen eigenen mit denselben Änderungen (`custom/mpv-windows`).

## Besetzung unter der Zeitleiste

Im Player steht vor „Kapitel“ und „Warteschlange“ als erste Seite „Besetzung“
(Bild, Name, Rolle), am Handy nach dem Hochwischen, mit Fernbedienung oder
Pfeiltasten nach unten. Filme zeigen die Besetzung des Films, Folgen zuerst die
Personen der Folge, dann wer sonst noch in dieser Staffel mitspielt. Plex kennt
nur die Besetzung der ganzen Serie; wer davon in der Staffel ist, sagen deren
Folgen (bis zu 30, eine Abfrage). Nennen die Folgen nur ihre Gäste, bleibt die
ganze Serie stehen. Auswählen tut nichts. Geladen wird sie erst 2 s nach dem
ersten Bild (`_loadCastSoon`), damit kein Start darauf wartet. Code:
`lib/services/playback_cast.dart`, `content_strip.dart`.

In der Warteschlange steht mit Fernbedienung und am PC „S2 E3“ vor dem Titel, am
Handy weiter hinter der Serie.

## Kurze Menüs im Player

**Audio und Untertitel** (`short_track_sheet.dart`, `short_track_list.dart`)
zeigt nur Sprachen. Jede Auswahl schließt das Menü sofort, auch auf der Seite
„Untertitel suchen“.
- **Audio**: nur die Sprache der App und Englisch, je eine Zeile. Andere nur,
  wenn es keine der beiden gibt. Kommentar- und Hörfilmspuren stehen nie für
  ihre Sprache. „Weitere“ zeigt alle Spuren mit Format (`TrackSheet`).
- **Untertitel**: nur die Sprache der App und Englisch: der volle aus der Datei,
  sonst die schon geladene Datei, sonst der beste Treffer aus dem Internet
  (`OnlineSubtitles`: passt genau zur Datei, dann Bewertung, dann ohne
  Hörgeschädigten-Text; nie „erzwungen“).
  Gesucht wird beim Öffnen des Menüs, das Ergebnis gilt 30 Minuten.
- **Schalter neben „Untertitel“**: Aus schaltet sie ab, An wieder den, der in
  diesem Video zuletzt lief, sonst die erste Sprache, für die es einen gibt.
- **Das Gerät merkt sich an oder aus und die Sprache** (`DeviceSubtitles`,
  Einstellung `subtitles_on_device`, nur Plex): Was man selbst wählt, gilt dort
  für jedes weitere Video, bis man es ändert. Vor der ersten Wahl entscheidet
  wie bisher der Server. Fehlt die Sprache, kommt Deutsch, sonst Englisch.
  Beim Wechsel zum nächsten Video geht nur mit, was dazu passt
  (`subtitlePreferenceForNextItem`). Geladen wird dafür nichts. 5 s nach dem Start
  erfährt Plex, was so von selbst läuft (`reportRunningSubtitle`), sonst fehlt es in
  den Serveraufgaben und im Plex-Dashboard. Nicht beim Umwandeln.
- **Erzwungene gehen nie von selbst an**, auch nicht, wenn der Server oder die
  Datei sie vorgibt. Selbst gewählt gelten sie nur für dieses Video.
- **Erzwungene ohne Kennzeichnung** (`unmarkedForcedIndex`): Ist ein Untertitel
  in der Datei ohne Namen, als Standard gesetzt und in der Sprache der
  Standard-Tonspur, gilt er als erzwungen, sofern die Datei in derselben Sprache
  noch einen anderen hat. Sonst nähme das Menü ihn, und es erschiene fast nichts.
- **Bericht beim Auswählen** (`subtitle_shown_report.dart`, nur mit „Startzeiten
  messen“): eine Minute lang, ob der gewählte Untertitel aus der Datei Text oder
  Bilder liefert, geht dorthin, wo die Startzeiten sind.
- **Auto-Sync** (Plex): Kann der Server eine Datei an die Stimmen im Video
  angleichen (`canAutoSync`), holt die App sie immer so (`autoAdjustSubtitle=1`).
  Im Startbericht steht, für wie viele das galt.
- **Untertitel suchen**: Zur Wahl stehen nur Deutsch und Englisch
  (`_searchLanguages`). Darüber steht aus der Datei, was im Menü fehlt: erzwungene
  und weitere derselben Sprache. Kann der Server nicht suchen, steht der Rest
  hinter „Weitere“.
- Geladen wird im Hintergrund, mehrere nacheinander (`_downloadSubtitle`). Der
  Server sagt sofort ja und schweigt, wenn die Datei dann nicht kommt. Beim
  besten Treffer sucht die App deshalb vor dem Laden neu und nimmt nach 7 s den
  nächsten, höchstens drei; was nie kam, steht beim nächsten Mal hinten. Einen
  selbst ausgesuchten lädt sie allein und wartet 20 s. Hat der Server die Datei
  schon (`sourceKey`), schaltet sie diese ein.
- Wird gemessen, geht zu jedem Laden ein Bericht an den Server mit den
  Startzeiten (`subtitle_download_report.dart`), ohne Titel und Adressen.
- **Zu Hause zuerst der eigene Server** (`home_subtitles.dart`, Programm in
  `custom/server`): Bazarr sucht, legt die Datei neben das Video, und der
  Helfer gibt ihren Text heraus. Die App schaltet ihn in den laufenden Film
  (`HomeSubtitleTrack`, Nummer unter null), lässt Plex den Eintrag neu einlesen
  und wählt die Datei dort aus, sobald Plex sie kennt. Klappt das nicht, geht es
  weiter wie oben über Plex. „Untertitel suchen“ fragt weiter nur Plex. Im
  Heimnetz sucht das Menü deshalb nicht mehr im Voraus.
  Das Auswählen geht weiter, wenn man das Video vorher schließt.
  Bazarr lädt nie von selbst: Der Helfer legt ein Sprachprofil ohne Sprachen an
  und gibt es nur Videos, für die etwas geladen wird. Um 23:30 Uhr lädt er mit dem
  Rest vom Tageslimit auf Vorrat, in dieser Reihenfolge: (1) heute und gestern
  angefangene Filme, (2) die nächsten 10 Folgen heute und gestern angefangener
  Serien, (3) heute und gestern hinzugefügte Filme, (4) die ersten 2 Folgen
  aller Serien, (5) alle Filme, neue zuerst, (6) von jeder Serie reihum eine
  weitere Folge. 1 und 2 in der Sprache der Serie (zuletzt angefragt oder auf
  der Seite gewählt), sonst in der meistgefragten, 3 bis 6 auf Deutsch und Englisch. Schon
  Geschautes erst bei 4 bis 6. Wozu es nichts gab,
  ruht 7 Tage und kommt bei 4 bis 6 erst nach allem anderen wieder. Es
  zählen Dateien neben dem Video und volle Untertitel im Video, erzwungene nie.
  Die erkennt man oft nur am Namen der Spur, und der steht nur in Bazarrs
  Datenbank (`/bazarr-db`, nur lesen). Fehlt sie, zählen nur Dateien.
  Von den auf Vorrat geladenen erfährt Plex über Bazarr (Settings → Plex).
  Mehrere Anbieter (OpenSubtitles, SubDL): Es geht weiter, bis keiner mehr etwas
  hergibt, höchstens 300 Suchen am Abend. Die 7 Tage Ruhe gelten nur, wenn alle
  Anbieter gesucht haben. Hat ein geladener Untertitel weniger als zwei Zeilen in
  drei Minuten, ist er wohl ein nicht gekennzeichneter erzwungener: Bazarr löscht
  und sperrt ihn, und der nächstbeste kommt dran, höchstens zwei.
  Suchten nur noch einzelne Anbieter, weil andere am Limit sind, merkt sich das
  Programm welche (`gesucht`). Der Abendlauf überspringt das dann, solange kein
  anderer frei ist, sonst käme er nicht voran.
  Bei Videos mit 25 Bildern/s rechnet Bazarr einen Untertitel für 23,976 um
  (`fit_pace`), erkannt daran, dass er länger ist als das Video. Sonst läuft er
  immer weiter weg, Auto-Sync gleicht das nicht aus.
  Ein Klick auf ein grünes DE oder EN gleicht die Datei mit dem Ton ab. Ist in
  Bazarr LAPSE eingestellt (`match_parts`), fragt das Programm den Container
  selbst: Es misst den Versatz in Stücken, immer an der Tonspur in der Sprache
  des Untertitels, und verschiebt jeden Abschnitt zwischen zwei Schnitten für
  sich. LAPSE allein streckt eine solche Datei nur gleichmäßig. Gespeichert wird
  erst, wenn LAPSE das Ergebnis im Ganzen bestätigt. Mit ffsubsync
  (`match_sound`) gibt es nur einen Versatz für alles, zur Kontrolle zweimal;
  widerspricht sich das, kommt die Datei neu.
  Das geschieht auch von selbst (`sound_clerk`): Neues gleich nach dem Laden,
  der Bestand nachts (`NACHTS`, 2 bis 8 Uhr), angefangene Serien zuerst. Erst
  eine schnelle Prüfung (rund 30 s), ausgerichtet (rund 5 Minuten) wird nur, was
  mehr als 0,7 s danebenliegt. Jede Datei kommt einmal dran (`passt` in
  `stand.json`), eine neu geladene wieder. Ein Klick auf der Seite oder der
  Abendlauf unterbricht es, danach fängt die Datei von vorn an.
  `folge-….en.andere` (nur per POST an `/hole`) schreibt alle Fassungen auf, die
  die Anbieter haben.
  Der grüne Kasten zeigt live, was gerade geschieht, auch wenn es die App oder
  der Abendlauf angestoßen hat; darunter die letzten fünf Ergebnisse.
  Was angefangen ist, meldet ein Plex-Webhook (`/plex`), von zu Hause und
  unterwegs. Die Seite auf Port 8097 zeigt, was als Nächstes dran ist, die
  Verläufe und alles auf dem Server mit Sprachen. Dort laden Knöpfe an
  Serie, Staffel, Folge und Film alles, was auf Deutsch und Englisch fehlt,
  ein Klick auf DE oder EN nur diese Sprache. Eine neue Fassung von
  `untertitel.py` übernimmt das Programm selbst, ohne Neustart des Containers.
- Gemerkte Dateiinfos (5 Minuten) gelten nicht mehr, sobald für das Video eine
  andere Spur gewählt wurde (`_streamsChosenAt` in `plex_client.dart`). Sonst
  fing es beim Wiederöffnen mit der alten an.
- Sprachnamen sind in der deutschen App deutsch (`german_language_names.dart`).

**Wiedergabeeinstellungen** sehen genauso aus (`lean_sheet.dart`): 440 breit,
Überschrift statt Titelleiste, Zeilen ohne Symbole.

Mit Fernbedienung steht die Markierung in jedem Menü zuerst auf dem obersten
Eintrag (`_focusFirstDescendant` in `overlay_sheet.dart`), vorher bei Listen mit
Knöpfen darunter auf dem ersten Knopf.

Wann das Video endet, steht am PC und Fernseher oben hinter der Länge
(„43 min (Endet 18:36)“) statt unten neben den Knöpfen.

## Einzelbilder (PC)

Strg+Umschalt+Rechts/Links geht in Pause ein Bild vor/zurück
(`ShortcutAction.frameForward/frameBackward`, in den Tastenkürzeln änderbar).

## Serveraufgaben

Der Knopf auf der Startseite (laufende Plex-Aufgaben, abbrechbar) ist auch auf
dem Handy da, nicht nur auf PC und Fernseher. Oben steht, was gerade abgespielt
wird (`/status/sessions`, `PlexPlaySession`): Cover, Titel (Serie mit
„S2E1“), Sprache und die der Untertitel, wenn sie an sind, Person, Gerät, Art
der Wiedergabe („(Entfernt)“, wenn von außerhalb geschaut wird), wie lange der
Start gedauert hat (falls gemessen, siehe „Startzeiten sammeln“) und Stand. Plex
verrät das nur dem Besitzer des Servers und Admins, daher fehlt der Knopf auf allen Geräten bei
Profilen ohne Adminrechte (`ServerActivitiesButton.isFor`). Am Handy geht das Fenster über die ganze
Breite.

## PIN merken

Nach richtiger PIN-Eingabe für ein geschütztes Profil (Plex Home oder lokal)
fragt die App einmal „PIN merken?“. Gemerkte PINs liegen nur auf diesem Gerät
(SharedPreferences) und werden statt des PIN-Dialogs verwendet. Stimmt eine
gemerkte PIN nicht mehr, wird sie verworfen und der Dialog kommt wieder.
Zurücksetzen: Einstellungen → Erweitert → „Gemerkte PINs vergessen“.

## Updates vom Heimserver

- Jeder Build bekommt die Build-Nummer (`CUSTOM_BUILD` = GitHub run_number)
  und landet als Release `build-<Nummer>` auf GitHub.
- Auf dem Heimserver läuft alles in einem Container `plezy` im arr-Stack
  (`custom/server`, Ports 8097–8099). Die Programme liegen dort in
  `/appdata/plezy/programme`; nach einer Änderung dorthin kopieren und den
  Container neu starten. `updates.sh` spiegelt die Releases nach /appdata/plezy
  (10.1.1.3:8099) und schreibt `version.json`.
- Die App fragt beim Start und beim manuellen Aktualisieren im Hintergrund `http://10.1.1.3:8099/version.json`
  ab (`lib/services/custom_updater.dart`). Nicht erreichbar → nichts passiert.
  Jeder Knopf zum Aktualisieren fragt (`RefreshSpin.run`), auch Strg+R am PC und
  auch kurz nach „Später“; nur was die App von selbst neu lädt, wartet dann 30 min.
- Android: Download + System-Dialog „App aktualisieren?“ (einmalig „Unbekannte
  Apps installieren“ erlauben). Die geladene Datei bleibt liegen, bis der Build
  installiert ist (`custom_update_download.dart`): Kommt das Fenster nicht oder
  wird es abgebrochen, geht es mit „Installieren“ ohne neues Laden weiter. Der
  Dateiname trägt die Build-Nummer und der Installer startet als eigene Aufgabe;
  sonst holt Android nur den erledigten vom letzten Mal nach vorn. Die Prüfsumme
  rechnet Android aus (`sha256` im Kanal), in Dart dauert das am Stick sehr lange.
  Windows: PowerShell-Skript
  (`lib/services/windows_update_installer.dart`) tauscht die Dateien nach dem
  Beenden aus und startet neu. Plezy beendet sich erst, wenn das Skript
  wirklich läuft. Ein kleines Fenster zeigt die Schritte und bleibt bei einem
  Fehler offen; Protokoll: `%TEMP%\plezy-custom-update.log`.

## Auswahl statt Kontextmenü (Handy, PC)

Langer Druck (oder Rechtsklick) hakt eine Kachel an, weitere Tipps haken mehr
an. Oben erscheint `lib/widgets/media_selection_bar.dart` mit: gesehen,
Sammlung, bearbeiten (bei genau einer), „Mehr“ (dort auch Grafiken). Zustand:
`lib/services/media_selection.dart`. Zurück beendet die Auswahl. Der Fernseher
behält das Menü in gekürzter Form (`MediaContextMenu.compact`).

## Bearbeiten

Tag-Felder werden sofort gespeichert. Bild-Upload aus Dateien ist entfernt
(URL und Auswahl bleiben). „Grafiken“ ist ein eigener Punkt direkt unter
„Bearbeiten“ (`MetadataEditScreen(artwork: true)`).

## Build

`.github/workflows/custom-build.yml` baut bei jedem Push auf `custom`
(`[windows-only]` bzw. `[android-only]` in der Commit-Nachricht baut nur eins):

- **PlezyCustom-Android-Phone** – Handy-APK
- **PlezyCustom-Android-TV** – APK für Android TV / Fire TV
- **PlezyCustom-Windows** – portable Version (Ordner entpacken, `plezy.exe` starten)

Die App heißt „Plezy Custom“ und hat eine eigene App-ID, damit sie neben der
offiziellen Plezy-App installiert werden kann. Signiert wird mit dem Secret
`CUSTOM_KEYSTORE_BASE64`.

## Auf neuen Plezy-Stand bringen

```bash
git checkout main && git pull upstream main && git push origin main
git checkout custom && git rebase main && git push --force-with-lease origin custom
```
