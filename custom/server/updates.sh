#!/bin/sh
# Plezy Custom update mirror: copies the newest release assets from GitHub
# into $DATA and writes $DATA/version.json for the app.
API_URL="${API_URL:-https://api.github.com/repos/H4X0-R/plezy/releases?per_page=30}"
DATA="${DATA:-/data}"
INTERVAL="${INTERVAL:-90}"
STATE="$DATA/.state"
ASSETS="phone:PlezyCustom-Phone.apk tv:PlezyCustom-TV.apk windows:PlezyCustom-Windows.zip"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

write_version() {
  json='{}'
  for key in phone tv windows; do
    [ -f "$STATE/$key.build" ] || continue
    json=$(printf '%s' "$json" | jq -c \
      --arg k "$key" \
      --argjson b "$(cat "$STATE/$key.build")" \
      --arg f "$(cat "$STATE/$key.file")" \
      --arg s "$(cat "$STATE/$key.sha256")" \
      --argjson z "$(cat "$STATE/$key.size")" \
      '. + {($k): {build: $b, file: $f, sha256: $s, size: $z}}') || return 1
  done
  printf '%s\n' "$json" > "$DATA/.version.json.tmp" && mv -f "$DATA/.version.json.tmp" "$DATA/version.json"
}

sync_once() {
  rel="$STATE/releases.json"
  if ! curl -fsSL --max-time 60 -H 'Accept: application/vnd.github+json' -o "$rel.tmp" "$API_URL"; then
    log "GitHub nicht erreichbar oder Rate-Limit, nächster Versuch später"
    rm -f "$rel.tmp"
    return 1
  fi
  if ! jq -e 'type == "array"' "$rel.tmp" > /dev/null 2>&1; then
    log "Unerwartete Antwort von GitHub"
    rm -f "$rel.tmp"
    return 1
  fi
  mv -f "$rel.tmp" "$rel"

  changed=0
  for pair in $ASSETS; do
    key=${pair%%:*}
    file=${pair#*:}
    info=$(jq -r --arg f "$file" '
      [ .[]
        | select((.draft | not) and (.prerelease | not))
        | select(.tag_name | test("^build-[0-9]+$"))
        | (.tag_name | ltrimstr("build-") | tonumber) as $b
        | .assets[] | select(.name == $f)
        | {build: $b, url: .browser_download_url} ]
      | max_by(.build) // empty
      | "\(.build) \(.url)"' "$rel")
    [ -n "$info" ] || continue
    build=${info%% *}
    url=${info#* }
    have=$(cat "$STATE/$key.build" 2> /dev/null || echo 0)
    if [ "$build" -le "$have" ] && [ -f "$DATA/$file" ]; then
      continue
    fi
    log "Lade $file (Build $build)"
    tmp="$DATA/.$file.tmp"
    if ! curl -fsSL --max-time 900 -o "$tmp" "$url"; then
      log "Download von $file fehlgeschlagen"
      rm -f "$tmp"
      continue
    fi
    sha=$(sha256sum "$tmp" | cut -d' ' -f1)
    size=$(wc -c < "$tmp" | tr -d ' ')
    mv -f "$tmp" "$DATA/$file"
    printf '%s' "$file" > "$STATE/$key.file"
    printf '%s' "$sha" > "$STATE/$key.sha256"
    printf '%s' "$size" > "$STATE/$key.size"
    printf '%s' "$build" > "$STATE/$key.build"
    changed=1
    log "$file aktualisiert auf Build $build"
  done

  if [ "$changed" = 1 ] || [ ! -f "$DATA/version.json" ]; then
    write_version && log "version.json geschrieben"
  fi
  return 0
}

mkdir -p "$STATE"
log "Plezy-Update-Mirror gestartet (alle ${INTERVAL}s)"
while true; do
  sync_once
  [ "${ONCE:-0}" = 1 ] && break
  sleep "$INTERVAL"
done
