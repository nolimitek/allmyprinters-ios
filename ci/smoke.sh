#!/bin/sh
# App im Simulator starten, je Ansicht ein Bildschirmfoto + Diagnose (diag-*.json, amp.log) → ci-out/
# $1 = iphone | ipad (iPad + iPhone Duo). Die Teile laufen gleichzeitig auf getrennten Macs (17.12.2026). Gewartet wird auf das Ergebnis im
# Protokoll der App, nicht auf feste Sekunden: der Simulator ist je nach Mac verschieden schnell.
set -u
TEIL=${1:?iphone oder ipad}
OUT=ci-out; mkdir -p "$OUT"
APP=build/Build/Products/Debug-iphonesimulator/AllMyPrinters.app
BID=com.allmyprinters.app
SIMTXT="$OUT/simulator-$TEIL.txt"; FAIL=0
[ -d "$APP" ] || { echo "kein App-Paket unter $APP"; exit 1; }
zeit() { echo "[$(date +%T)] $*"; }
# Drucker-Nachbauten + Test-Kamera (MJPEG) auf 127.0.0.1 — der Simulator teilt das Netz des Mac
mocks() {
  ICN=$(ls /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/*.icns 2>/dev/null | head -1)
  sips -s format jpeg -Z 160 "$ICN" --out /tmp/amp-cam.jpg >/dev/null 2>&1 || echo "kein Testbild (sips)"
  nohup node ci/mocks.js /tmp/amp-cam.jpg > "$OUT/mocks-$TEIL.log" 2>&1 &
  for k in 1 2 3 4 5 6 7 8 9 10; do curl -s -m 1 -o /dev/null http://127.0.0.1:8765/snap && break; sleep 1; done
  echo "Test-Kamera: Bild $(wc -c < /tmp/amp-cam.jpg) B, /snap $(curl -s -m 3 http://127.0.0.1:8765/snap | wc -c) B, /stream $(curl -s -m 2 http://127.0.0.1:8765/stream | wc -c) B"
  lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -E "node|python" | awk '{print $1, $9}' | sort -u | head -20
}
bereit() {   # $1 Simulator: starten, App installieren, Protokolldatei merken
  zeit "Simulator startet"
  xcrun simctl boot "$1" 2>/dev/null || true
  xcrun simctl bootstatus "$1" -b >/dev/null
  xcrun simctl install "$1" "$APP" || { echo "Installation fehlgeschlagen"; FAIL=1; }
  L="$(xcrun simctl get_app_container "$1" "$BID" data 2>/dev/null)/Documents/amp.log"
  zeit "Simulator bereit"
}
anz() { n=$(grep -c -- "$1" "$L" 2>/dev/null); echo "${n:-0}"; }
warte() {   # $1 Muster im Protokoll der App, $2 Anzahl davor, $3 höchstens Sekunden
  e=$(($(date +%s) + $3))
  while [ "$(anz "$1")" -le "$2" ]; do
    [ "$(date +%s)" -lt "$e" ] || { zeit "ZEIT: „$1“ kam nicht in $3 s"; return 1; }
    sleep 1
  done
}
# Läuft die App noch? (28.11.2026: Builds 16/17 stürzten beim Start ab, der Lauf meldete trotzdem „success“)
alive() {   # $1 Simulator, $2 Name
  # mehrmals fragen: direkt nach dem Kaltstart antwortet launchctl im Simulator teils nicht (Fehlalarm 29.11.2026, App lief nachweislich)
  for k in 1 2 3 4 5 6; do
    xcrun simctl spawn "$1" launchctl list > /tmp/amp-ll.txt 2>&1
    grep -q "UIKitApplication:$BID" /tmp/amp-ll.txt && { echo "läuft: $2 ($(date +%T))"; return 0; }
    sleep 5
  done
  echo "ABGESTÜRZT: $2 ($(wc -l < /tmp/amp-ll.txt) Zeilen launchctl: $(head -1 /tmp/amp-ll.txt))"; FAIL=1
}
bild() { xcrun simctl io "$1" screenshot "$OUT/$2.png" >/dev/null 2>&1 || echo "kein Bild: $2"; }
shot() {   # $1 Ansicht (leer = Start, dort alle Prüfungen gegen die Nachbauten), $2 Dateiname
  xcrun simctl terminate "$U" "$BID" 2>/dev/null || true
  D=" diag ${1:-start} "; V=$(anz "$D")
  xcrun simctl launch "$U" "$BID" -ampHash "$1" -ampDiag 1 >/dev/null || echo "Start fehlgeschlagen: $1"
  if [ -z "$1" ]; then warte "$D" "$V" 360; else warte "$D" "$V" 120; fi
  alive "$U" "$2"
  bild "$U" "$2"
}
# „Link an meinen PC schicken“ → Teilen-Menü (17.12.2026), auf iPhone und iPad (dort braucht es einen Ankerpunkt, sonst Absturz)
teilen() {   # $1 Simulator, $2 Name
  xcrun simctl terminate "$1" "$BID" 2>/dev/null || true
  V=$(anz "getippt gtsend")
  xcrun simctl launch "$1" "$BID" -ampHash agent -ampTap gtsend >/dev/null || echo "Start fehlgeschlagen: $2"
  warte "getippt gtsend" "$V" 180
  alive "$1" "$2"
  bild "$1" "$2"
  if [ "$(anz "getippt gtsend")" -gt "$V" ] && grep "getippt gtsend" "$L" | tail -1 | grep -q "UIActivityViewController"; then echo "Teilen-Menü offen: $2"
  else echo "TEILEN-MENÜ FEHLT: $2 ($(grep "getippt" "$L" | tail -1))"; FAIL=1; fi
}
# Kauf im App Store (26.12.2026, ci/kauf): Preise, Kauf, Fehler, Freigabe der Eltern, Verlängerung, Erstattung gegen ci/AllMyPrinters.storekit
kauf() {   # $1 Simulator
  xcrun simctl terminate "$1" "$BID" 2>/dev/null || true
  zeit "Kauf-Prüfung"
  # macOS hat kein timeout: nach 15 Min. beendet alarm den Lauf
  perl -e 'alarm 900; exec @ARGV' xcodebuild test -project AllMyPrinters.xcodeproj -scheme Kauf -configuration Debug -destination "platform=iOS Simulator,id=$1" \
    -derivedDataPath build -parallel-testing-enabled NO -retry-tests-on-failure -test-iterations 2 CODE_SIGNING_ALLOWED=NO > "$OUT/kauf.log" 2>&1
  R=$?
  grep -E "^Test [Cc]ase|error:" "$OUT/kauf.log" | sort -u | cut -c1-300 | head -40
  if [ "$R" = 0 ] && grep -q "TEST SUCCEEDED" "$OUT/kauf.log"; then echo "Kauf ok"; else echo "KAUF FEHLER (Ende $R)"; tail -15 "$OUT/kauf.log"; FAIL=1; fi
}
schluss() {   # Protokoll der App: Seite darf nicht abgestürzt sein, kein Dauerfeuer; die häufigsten Zeilen zeigen die Ursache
  N=$(anz "WebContent beendet"); [ "$N" = 0 ] || { echo "SEITE ABGESTÜRZT: ${N}× „WebContent beendet“"; FAIL=1; }
  for f in "$@"; do
    [ -f "$f" ] || continue
    B=$(wc -c < "$f"); echo "Größe $(basename "$f"): $((B / 1024)) KB"
    if [ "$B" -gt 52428800 ]; then
      echo "PROTOKOLL-FLUT in $(basename "$f"), häufigste Zeilen:"; FAIL=1
      tail -n 200000 "$f" | LC_ALL=C sed -E 's/^[0-9TZ:.+ -]+//; s/[0-9a-fx]{5,}/N/g; s/[0-9]+/N/g' | LC_ALL=C cut -c1-160 | LC_ALL=C sort | uniq -c | sort -rn | head -8
    fi
  done
}

mocks
if [ "$TEIL" = iphone ]; then
  U=$(python3 ci/pick_sim.py 2>"$SIMTXT") || { cat "$SIMTXT"; exit 1; }
  cat "$SIMTXT"
  bereit "$U"
  xcrun simctl ui "$U" appearance light 2>/dev/null || true
  shot "" 01-start
  shot printers 02-drucker
  shot spools 03-spulen
  shot library 04-bibliothek
  shot models 04b-modelle
  shot settings 05-einstellungen
  shot agent 05b-agent
  teilen "$U" 05c-teilen
  xcrun simctl ui "$U" appearance dark 2>/dev/null || true
  shot printers 06-drucker-dunkel
  xcrun simctl ui "$U" appearance light 2>/dev/null || true
  # Agent-Modus: Seite allmyprinters.com/web in der App (Service Worker, WebSocket-Ersatz)
  xcrun simctl terminate "$U" "$BID" 2>/dev/null || true
  V=$(anz " diag agent ")
  xcrun simctl launch "$U" "$BID" -ampAgentURL "https://allmyprinters.com/web/" -ampDiag 1 >/dev/null || echo "Start Agent-Seite fehlgeschlagen"
  warte " diag agent " "$V" 120
  bild "$U" 07-agent
  cp "$(dirname "$L")"/*.json "$(dirname "$L")"/*.log "$OUT/" 2>/dev/null
  zeit "Systemprotokoll"
  xcrun simctl spawn "$U" log show --last 20m --style compact --predicate 'subsystem == "com.allmyprinters.app" OR process == "AllMyPrinters"' > "$OUT/system.log" 2>/dev/null || true
  schluss "$OUT/amp.log" "$OUT/system.log"
  grep -q "^.*start " "$OUT/amp.log" 2>/dev/null || { echo "kein Startprotokoll (amp.log)"; FAIL=1; }
  [ -s "$OUT/diag-start.json" ] || { echo "keine Diagnose (diag-start.json)"; FAIL=1; }
  # 29.12.2026: Die Simulatoren iOS 27.0 + 27.2 liefern über xcodebuild die echten Produkte statt ci/AllMyPrinters.storekit → hier nicht prüfbar.
  # Der Kauf läuft deshalb getrennt (Zweig kauf-test); KAUF=1 schaltet ihn hier wieder ein, sobald Apple das behebt
  if [ "${KAUF:-0}" = 1 ]; then kauf "$U"; else echo "Kauf HIER NICHT geprüft (getrennt: Zweig kauf-test)"; fi   # zuletzt: installiert die App neu
else
  # iPad (25.11.2026, App Store: die App ist auch fürs iPad freigeschaltet, Apple prüft dort ebenfalls) — Drucker, Modellsuche, Einstellungen
  P=$(xcrun simctl list devices available -j | python3 -c "
import json,sys,re
d=json.load(sys.stdin); best=None
for rt,devs in d['devices'].items():
  if '.iOS-' not in rt: continue
  v=tuple(int(x) for x in rt.split('.iOS-')[-1].split('-') if x.isdigit())
  for x in devs:
    if x['name'].startswith('iPad'):
      k=(v,'13-inch' in x['name'] or '12.9' in x['name'],'Pro' in x['name'],x['name'])
      if best is None or k>best[0]: best=(k,x['udid'],x['name'])
print(best[1] if best else ''); sys.stderr.write((best[2] if best else 'kein iPad')+'\\n')" 2>>"$SIMTXT")
  tail -1 "$SIMTXT"
  if [ -n "$P" ]; then
    bereit "$P"
    for v in printers models settings; do
      xcrun simctl terminate "$P" "$BID" 2>/dev/null || true
      V=$(anz " geladen ")
      xcrun simctl launch "$P" "$BID" -ampHash "$v" >/dev/null || echo "iPad-Start fehlgeschlagen: $v"
      warte " geladen " "$V" 120; sleep 15   # ohne Diagnose meldet die App nur das Laden: Inhalt (Modellbilder) noch aufbauen lassen
      alive "$P" "iPad $v"
      bild "$P" "08-ipad-$v"
    done
    teilen "$P" 08-ipad-teilen
    cp "$L" "$OUT/amp-ipad.log" 2>/dev/null
    xcrun simctl spawn "$P" log show --last 5m --style compact --predicate 'process == "AllMyPrinters"' 2>/dev/null | grep -i -E "terminat|crash|exception" | head -20 > "$OUT/ipad-fehler.txt" || true
    schluss "$OUT/amp-ipad.log"
    xcrun simctl shutdown "$P" 2>/dev/null || true
  fi
  # iPhone Duo (faltbar, Meldung #36): nur prüfen, ob die App läuft — Bild, falls simctl eines liefert
  F=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(next((x['udid'] for rt in sorted(d['devices'],reverse=True) if '.iOS-' in rt for x in d['devices'][rt] if x['name']=='iPhone Duo'),''))")
  if [ -n "$F" ]; then
    bereit "$F"
    V=$(anz " geladen ")
    xcrun simctl launch "$F" "$BID" -ampHash printers >/dev/null || echo "Duo-Start fehlgeschlagen"
    warte " geladen " "$V" 120; sleep 15
    alive "$F" "iPhone Duo"
    xcrun simctl io "$F" screenshot "$OUT/09-duo.png" 2>&1 | tail -2
  fi
fi
ls -la "$OUT"
[ "$FAIL" = 0 ] && zeit "TEIL OK: $TEIL" || { zeit "TEIL FEHLER: $TEIL"; exit 1; }
