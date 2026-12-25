#!/bin/sh
# Prüflauf auf GitHub-macOS-Rechnern (09.12.2026): FFmpeg wie der Agent es aufruft, dann (wenn $AMP_MAC_BASE/install.txt da ist)
# Installation → Dienst läuft als Benutzer → Update über die signierte Test-Versionsliste → Neustart → erneut installieren → entfernen.
#   sh ci/test.sh <ffmpeg-ordner> <bericht-ordner>
# Bericht: <bericht>/report.txt (OK/FEHL je Zeile), Protokolle gekürzt. Öffentliches Repo: nichts Persönliches hineinschreiben.
set -u
FF=$(cd "$1" && pwd)/ffmpeg
R=$(mkdir -p "$2" && cd "$2" && pwd)
REP="$R/report.txt"; : > "$REP"
HERE=$(cd "$(dirname "$0")/.." && pwd)
ok() { if [ "$1" = 0 ]; then echo "OK   $2" | tee -a "$REP"; else echo "FEHL $2" | tee -a "$REP"; fi; }
T=$(mktemp -d)
echo "macOS $(sw_vers -productVersion) $(uname -m)" | tee -a "$REP"

# ── FFmpeg ──
"$FF" -hide_banner -loglevel error -f lavfi -i testsrc=size=1920x1080:rate=10 -t 3 -c:v mpeg4 -q:v 5 "$T/clip.mp4"; ok $? "ffmpeg: Testfilm erzeugt"
# cam.js/hacam.js: Einzelbilder aus einem Strom (fps + scale, MJPEG in die Pipe)
"$FF" -hide_banner -loglevel error -i "$T/clip.mp4" -an -vf "fps=2,scale='min(1280,iw)':-2" -q:v 6 -f image2pipe -c:v mjpeg pipe:1 > "$T/out.mjpeg"
[ -s "$T/out.mjpeg" ] && [ "$(head -c 2 "$T/out.mjpeg" | od -An -tx1 | tr -d ' ')" = ffd8 ]; ok $? "ffmpeg: Einzelbilder als MJPEG ($(wc -c < "$T/out.mjpeg") B)"
# watch.js: Graustufen für die Plattenprüfung
head -c 200000 "$T/out.mjpeg" > "$T/one.jpg"
"$FF" -hide_banner -loglevel error -f image2pipe -i pipe:0 -vf "scale=64:48:flags=area,format=gray" -frames:v 1 -f rawvideo pipe:1 < "$T/one.jpg" > "$T/gray.raw"
[ "$(wc -c < "$T/gray.raw" | tr -d ' ')" = 3072 ]; ok $? "ffmpeg: Graustufen 64×48 ($(wc -c < "$T/gray.raw" | tr -d ' ') B)"
# TLS über Secure Transport (wie RTSPS der Bambu-Kamera)
"$FF" -hide_banner -loglevel error -i https://allmyprinters.com/web/_/icon-512.png -frames:v 1 -f image2 -c:v mjpeg "$T/https.jpg"
[ -s "$T/https.jpg" ]; ok $? "ffmpeg: https (Secure Transport)"
codesign -v "$FF" 2>/dev/null; ok $? "ffmpeg: Signatur gültig"

# ── Installation ──
BASE=${AMP_MAC_BASE:-}
if [ -z "$BASE" ] || ! curl -fsS -o "$T/install.txt" "$BASE/install.txt?t=$(date +%s)"; then
  echo "---- keine Test-Installation unter $BASE (übersprungen)" | tee -a "$REP"
  exit 0
fi
V1=$(awk '$1=="version"{print $2}' "$T/install.txt")
V2=$(curl -fsS "$BASE/next.txt?t=$(date +%s)" 2>/dev/null || true)
echo "Version $V1, Update auf ${V2:-–}" | tee -a "$REP"
H() { curl -fs --max-time 3 http://127.0.0.1:8090/health; }
VER() { H | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'; }
export AMP_NO_OPEN=1 AMP_UPDATE_URL="$BASE/latest.json" AMP_UPDATE_DELAY=15 AMP_PING=off AMP_REMOTE=off AMP_PUSH=off
sh "$HERE/install.sh" > "$R/install-1.txt" 2>&1; ok $? "install.sh läuft durch"
[ "$(VER)" = "$V1" ] || [ "$(VER)" = "$V2" ]; ok $? "Agent antwortet (/health $(VER))"
P=$(pgrep -f "src/server.js" | head -1)
[ -n "$P" ] && [ "$(ps -o user= -p "$P" | tr -d ' ')" = "$(id -un)" ]; ok $? "Agent läuft als Benutzer, nicht als root"
sudo launchctl print system/com.allmyprinters.agent > "$T/lc.txt" 2>&1; grep -q "state = running" "$T/lc.txt"; ok $? "launchd: Dienst läuft"
[ -d "/Applications/AllMyPrinters Agent.app" ]; ok $? "Verknüpfung in /Applications"
curl -fs -o /dev/null http://127.0.0.1:8090/www/index.html; ok $? "Oberfläche /www/index.html"
H | grep -q '"printing"'; ok $? "/health meldet printing (Wach halten)"
[ -x "$HOME/Library/Application Support/AllMyPrinters/runtime/ffmpeg/ffmpeg" ]; ok $? "FFmpeg mitinstalliert"
if [ -n "$V2" ]; then
  i=0; while [ "$(VER)" != "$V2" ] && [ $i -lt 120 ]; do sleep 2; i=$((i + 2)); done
  [ "$(VER)" = "$V2" ]; ok $? "Update $V1 → $V2 über signierte Versionsliste (${i}s)"
fi
# eingebaute Fehldruck-Erkennung (25.12.2026) mit den installierten Dateien
RT="$HOME/Library/Application Support/AllMyPrinters/runtime"
APPD=$(find "$HOME/Library/Application Support/AllMyPrinters" -name spaghetti-worker.js -print 2>/dev/null | sort | tail -1); APPD=$(dirname "$(dirname "$APPD")")
"$RT/node/bin/node" "$HERE/ci/spag.js" "$APPD" "$RT/ffmpeg/ffmpeg" > "$T/spag.txt" 2>&1; echo "---- Erkennung ($?), $(find "$HOME/Library/Application Support/AllMyPrinters" -name ort.node.min.js | wc -l | tr -d ' ')x ort" >> "$T/spag.txt"; cat "$T/spag.txt" | sed "s#$HOME#~#g" | tee -a "$REP"
VB=$(VER)
sudo launchctl kickstart -k system/com.allmyprinters.agent; sleep 2
i=0; while ! H >/dev/null && [ $i -lt 60 ]; do sleep 1; i=$((i + 1)); done
[ "$(VER)" = "$VB" ]; ok $? "Neustart des Dienstes: wieder da mit $VB"
NP=$(pgrep -f "src/server.js" | wc -l | tr -d ' ')
[ "$NP" = 1 ]; ok $? "genau ein Agent-Prozess ($NP)"
sh "$HERE/install.sh" > "$R/install-2.txt" 2>&1; ok $? "erneut installieren (Aktualisieren)"
[ "$(VER)" = "$VB" ]; ok $? "nach erneutem Installieren: $VB (Update bleibt)"
[ -d "$HOME/Library/Application Support/AllMyPrinters/data" ]; ok $? "Datenordner da"
sh "$HERE/install.sh" --uninstall > "$R/uninstall.txt" 2>&1; ok $? "entfernen"
sleep 2
! H >/dev/null; ok $? "nach dem Entfernen: Port frei"
[ ! -f /Library/LaunchDaemons/com.allmyprinters.agent.plist ] && [ ! -d "/Applications/AllMyPrinters Agent.app" ]; ok $? "Dienst-Datei und Verknüpfung weg"
[ -d "$HOME/Library/Application Support/AllMyPrinters/data" ] && [ ! -d "$HOME/Library/Application Support/AllMyPrinters/runtime" ]; ok $? "Daten bleiben, Programm weg"
pgrep -f "src/server.js" >/dev/null; [ $? != 0 ]; ok $? "kein Agent-Prozess mehr"
L="$HOME/Library/Logs/AllMyPrinters"
for f in launcher.log agent.log launchd.log; do [ -f "$L/$f" ] && tail -n 60 "$L/$f" > "$R/$f"; done
grep -q "^FEHL" "$REP" && exit 1
exit 0
