#!/bin/sh
# Startet die drei Plezy-Programme und holt jedes zurück, das sich beendet.
cd "$(dirname "$0")" || exit 1
export PYTHONUNBUFFERED=1

run() {
  while true; do
    "$@"
    echo "Beendet: $*, neuer Start in 10 s"
    sleep 10
  done
}

run python startzeiten.py &
run env DATA=/data/untertitel python untertitel.py &

# Der Update-Server braucht drei Pakete. Ohne Internet laufen die beiden
# anderen trotzdem schon.
until command -v busybox-extras > /dev/null || apk add --no-cache curl jq busybox-extras > /dev/null; do
  echo "Pakete nicht geladen, neuer Versuch in 10 s"
  sleep 10
done
run busybox-extras httpd -f -p 8099 -h /data &
run sh updates.sh
