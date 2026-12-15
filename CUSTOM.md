# Plezy Custom – persönlicher Fork

Dieser Branch (`custom`) enthält eigene Anpassungen gegenüber dem Original
[edde746/plezy](https://github.com/edde746/plezy). Der Branch `main` bleibt ein
unveränderter Spiegel des Originals.

## Untersammlungen (verschachtelte Sammlungen)

Eine Sammlung mit dem Label `parent:<Titel>` wird als Untersammlung der
Sammlung `<Titel>` (gleiche Bibliothek, Groß-/Kleinschreibung egal) behandelt:

- In der Sammlungsübersicht der Bibliothek wird sie **ausgeblendet**.
- In der übergeordneten Sammlung erscheint **unten** ein Abschnitt
  **„Sammlungen“** mit allen Untersammlungen, darüber wie gewohnt alle Titel.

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

In der normalen Filmliste blendet die App Untersammlungen ebenfalls aus: Sie
bittet Plex, Einträge mit einer `parent:`-Beschriftung gar nicht erst zu
liefern, damit Scrollen und Buchstaben-Sprung stimmen. Dafür die Untersammlung
in Plex auf **„Objekte ausblenden, Sammlung anzeigen“** stellen – ihre Filme
verschwinden dann hinter der (ausgeblendeten) Untersammlung.

Unter „Alle“ der übergeordneten Sammlung werden Titel, die in einer
Untersammlung stecken, ausgeblendet, damit nichts doppelt erscheint.

Code: `lib/services/sub_collections.dart`, Anpassungen in
`lib/screens/collection_detail_screen.dart` und
`lib/screens/libraries/tabs/library_collections_tab.dart`,
`lib/services/plex_client.dart` (Filter in `fetchLibraryPagedContent`).

## Build

`.github/workflows/custom-build.yml` baut bei jedem Push auf `custom`:

- **PlezyCustom-Android** – eine APK für Handy und Android TV
- **PlezyCustom-Windows** – portable Version (Ordner entpacken, `plezy.exe` starten)

Die App heißt „Plezy Custom“ und hat eine eigene App-ID, damit sie neben der
offiziellen Plezy-App installiert werden kann. Signiert wird mit dem Secret
`CUSTOM_KEYSTORE_BASE64`.

## Auf neuen Plezy-Stand bringen

```bash
git checkout main && git pull upstream main && git push origin main
git checkout custom && git rebase main && git push --force-with-lease origin custom
```
