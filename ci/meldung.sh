#!/bin/sh
# Ende einer Datei als GitHub-Meldung ausgeben: $1 Titel, $2 Datei. Meldungen sind über die API lesbar, auch wenn der Zweig ci nicht ankommt (17.12.2026).
[ -s "$2" ] && T=$(tail -c 3500 "$2") || T="(leer: $2)"
printf '::error title=%s::%s\n' "$1" "$(printf '%s' "$T" | tr -d '\r' | sed 's/%/%25/g' | awk '{printf "%s%%0A", $0}')"
