#!/bin/sh
# App im iPhone-Simulator starten, je Ansicht ein Bildschirmfoto + Diagnose (diag-*.json, amp.log) → ci-out/
set -u
OUT=ci-out; mkdir -p "$OUT"
APP=build/Build/Products/Debug-iphonesimulator/AllMyPrinters.app
BID=com.allmyprinters.app
[ -d "$APP" ] || { echo "kein App-Paket unter $APP"; exit 1; }
U=$(python3 ci/pick_sim.py 2>"$OUT/simulator.txt") || { cat "$OUT/simulator.txt"; exit 1; }
cat "$OUT/simulator.txt"
xcrun simctl boot "$U" 2>/dev/null || true
xcrun simctl bootstatus "$U" -b >/dev/null
xcrun simctl ui "$U" appearance light 2>/dev/null || true
xcrun simctl install "$U" "$APP"
# Drucker-Nachbauten + Test-Kamera (MJPEG) auf 127.0.0.1 — der Simulator teilt das Netz des Mac
ICN=$(ls /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/*.icns 2>/dev/null | head -1)
sips -s format jpeg -Z 160 "$ICN" --out /tmp/amp-cam.jpg >/dev/null 2>&1 || echo "kein Testbild (sips)"
nohup node ci/mocks.js /tmp/amp-cam.jpg > "$OUT/mocks.log" 2>&1 &
for k in 1 2 3 4 5 6 7 8 9 10; do curl -s -m 1 -o /dev/null http://127.0.0.1:8765/snap && break; sleep 1; done
echo "Test-Kamera: Bild $(wc -c < /tmp/amp-cam.jpg) B, /snap $(curl -s -m 3 http://127.0.0.1:8765/snap | wc -c) B, /stream $(curl -s -m 2 http://127.0.0.1:8765/stream | wc -c) B"
lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -E "node|python" | awk '{print $1, $9}' | sort -u | head -20
# Läuft die App noch? (28.11.2026: Builds 16/17 stürzten beim Start ab, der Lauf meldete trotzdem „success“)
FAIL=0
alive() {   # $1 Simulator, $2 Name
  # mehrmals fragen: direkt nach dem Kaltstart antwortet launchctl im Simulator teils nicht (Fehlalarm 29.11.2026, App lief nachweislich)
  for k in 1 2 3 4 5 6; do
    xcrun simctl spawn "$1" launchctl list > /tmp/amp-ll.txt 2>&1
    grep -q "UIKitApplication:$BID" /tmp/amp-ll.txt && { echo "läuft: $2 ($(date +%T))"; return 0; }
    sleep 5
  done
  echo "ABGESTÜRZT: $2 ($(wc -l < /tmp/amp-ll.txt) Zeilen launchctl: $(head -1 /tmp/amp-ll.txt))"; FAIL=1
}
shot() {   # $1 Ansicht (leer = Start, dort alle Prüfungen gegen die Nachbauten), $2 Dateiname
  xcrun simctl terminate "$U" "$BID" 2>/dev/null || true
  xcrun simctl launch "$U" "$BID" -ampHash "$1" -ampDiag 1 >/dev/null || echo "Start fehlgeschlagen: $1"
  if [ -z "$1" ]; then sleep 170; else sleep 20; fi   # 170 s: + 3 WebRTC-Prüfungen à ~12 s (26.11.2026)
  alive "$U" "$2"
  xcrun simctl io "$U" screenshot "$OUT/$2.png" >/dev/null 2>&1 || echo "kein Bild: $2"
}
shot "" 01-start
shot printers 02-drucker
shot spools 03-spulen
shot library 04-bibliothek
shot models 04b-modelle
shot settings 05-einstellungen
shot agent 05b-agent
# „Link an meinen PC schicken“ → Teilen-Menü (17.12.2026), auf iPhone und iPad (dort braucht es einen Ankerpunkt, sonst Absturz)
teilen() {   # $1 Simulator, $2 Name
  xcrun simctl terminate "$1" "$BID" 2>/dev/null || true
  xcrun simctl launch "$1" "$BID" -ampHash agent -ampTap gtsend >/dev/null || echo "Start fehlgeschlagen: $2"
  L="$(xcrun simctl get_app_container "$1" "$BID" data 2>/dev/null)/Documents/amp.log"
  for k in $(seq 1 45); do grep -q "getippt gtsend" "$L" 2>/dev/null && break; sleep 2; done   # auf das Ergebnis warten, höchstens 90 s
  alive "$1" "$2"
  xcrun simctl io "$1" screenshot "$OUT/$2.png" >/dev/null 2>&1 || echo "kein Bild: $2"
  grep "getippt gtsend" "$L" | tail -1 | grep -q "UIActivityViewController" && echo "Teilen-Menü offen: $2" || { echo "TEILEN-MENÜ FEHLT: $2 ($(grep "getippt" "$L" | tail -1))"; FAIL=1; }
}
teilen "$U" 05c-teilen
xcrun simctl ui "$U" appearance dark 2>/dev/null || true
shot printers 06-drucker-dunkel
xcrun simctl ui "$U" appearance light 2>/dev/null || true
# Agent-Modus: Seite allmyprinters.com/web in der App (Service Worker, WebSocket-Ersatz)
xcrun simctl terminate "$U" "$BID" 2>/dev/null || true
xcrun simctl launch "$U" "$BID" -ampAgentURL "https://allmyprinters.com/web/" -ampDiag 1 >/dev/null || echo "Start Agent-Seite fehlgeschlagen"
sleep 30
xcrun simctl io "$U" screenshot "$OUT/07-agent.png" >/dev/null 2>&1 || echo "kein Bild: 07-agent"
# iPad (25.11.2026, App Store: die App ist auch fürs iPad freigeschaltet, Apple prüft dort ebenfalls) — Drucker, Modellsuche, Einstellungen quer und hoch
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
print(best[1] if best else ''); sys.stderr.write((best[2] if best else 'kein iPad')+'\\n')" 2>>"$OUT/simulator.txt")
if [ -n "$P" ]; then
  tail -1 "$OUT/simulator.txt"
  xcrun simctl boot "$P" 2>/dev/null || true
  xcrun simctl bootstatus "$P" -b >/dev/null
  xcrun simctl install "$P" "$APP"
  for v in printers models settings; do
    xcrun simctl terminate "$P" "$BID" 2>/dev/null || true
    xcrun simctl launch "$P" "$BID" -ampHash "$v" >/dev/null || echo "iPad-Start fehlgeschlagen: $v"
    sleep 20
    alive "$P" "iPad $v"
    xcrun simctl io "$P" screenshot "$OUT/08-ipad-$v.png" >/dev/null 2>&1 || echo "kein Bild: iPad $v"
  done
  teilen "$P" 08-ipad-teilen
  xcrun simctl spawn "$P" log show --last 5m --style compact --predicate 'process == "AllMyPrinters"' 2>/dev/null | grep -i -E "terminat|crash|exception" | head -20 > "$OUT/ipad-fehler.txt" || true
  xcrun simctl shutdown "$P" 2>/dev/null || true
fi
D=$(xcrun simctl get_app_container "$U" "$BID" data 2>/dev/null)
[ -n "$D" ] && cp "$D"/Documents/*.json "$D"/Documents/*.log "$OUT/" 2>/dev/null
xcrun simctl spawn "$U" log show --last 20m --style compact --predicate 'subsystem == "com.allmyprinters.app" OR process == "AllMyPrinters"' > "$OUT/system.log" 2>/dev/null || true
ls -la "$OUT"
# iPhone Duo (faltbar, Meldung #36): nur prüfen, ob die App läuft — Bild, falls simctl eines liefert
F=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(next((x['udid'] for rt in sorted(d['devices'],reverse=True) if '.iOS-' in rt for x in d['devices'][rt] if x['name']=='iPhone Duo'),''))")
if [ -n "$F" ]; then
  xcrun simctl boot "$F" 2>/dev/null || true
  xcrun simctl bootstatus "$F" -b >/dev/null
  xcrun simctl install "$F" "$APP"
  xcrun simctl launch "$F" "$BID" -ampHash printers >/dev/null || echo "Duo-Start fehlgeschlagen"
  sleep 25
  alive "$F" "iPhone Duo"
  xcrun simctl io "$F" screenshot "$OUT/09-duo.png" 2>&1 | tail -2
fi
grep -q "^.*start " "$OUT/amp.log" 2>/dev/null || { echo "kein Startprotokoll (amp.log)"; FAIL=1; }
[ -s "$OUT/diag-start.json" ] || { echo "keine Diagnose (diag-start.json)"; FAIL=1; }
[ "$FAIL" = 0 ] && echo "SMOKE OK" || { echo "SMOKE FEHLER"; exit 1; }
