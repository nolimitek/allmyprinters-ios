#!/bin/sh
# FFmpeg für den AllMyPrinters Agent auf macOS bauen (09.12.2026) — LGPL v2.1+ (kein --enable-gpl/--enable-nonfree),
# statisch, ohne fremde Bibliotheken: TLS über Apples Secure Transport (RTSPS der Bambu-Kameras, https), zlib aus dem System.
# --disable-autodetect: nichts aus Homebrew einbinden (läuft sonst nur auf dem Bau-Rechner).
#   sh ci/build-ffmpeg.sh <ausgabeordner>      (auf macOS; nasm nur für Intel nötig)
# Quelltext: https://ffmpeg.org/releases/ffmpeg-$FFV.tar.xz (Prüfsumme unten), dieses Skript = Bauanleitung (LGPL §6).
set -eu
FFV=8.1.4
FFSHA=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
OUT=$(mkdir -p "$1" && cd "$1" && pwd)
W=$(mktemp -d)
cd "$W"
curl -fsSL --retry 3 -o ff.tar.xz "https://ffmpeg.org/releases/ffmpeg-$FFV.tar.xz"
echo "$FFSHA  ff.tar.xz" | shasum -a 256 -c -
tar -xJf ff.tar.xz
cd "ffmpeg-$FFV"
MIN=13.0
ARCH=$(uname -m)
./configure --prefix="$W/inst" --disable-autodetect --enable-securetransport --enable-zlib \
  --disable-doc --disable-ffplay --disable-ffprobe --disable-debug --enable-static --disable-shared \
  --disable-indevs --enable-indev=lavfi --disable-outdevs \
  --extra-cflags="-mmacosx-version-min=$MIN" --extra-ldflags="-mmacosx-version-min=$MIN" > "$OUT/configure.txt" 2>&1 || { tail -40 "$OUT/configure.txt"; exit 1; }
make -j"$(sysctl -n hw.ncpu)" > "$OUT/make.txt" 2>&1 || { tail -60 "$OUT/make.txt"; exit 1; }
cp ffmpeg "$OUT/ffmpeg"
strip "$OUT/ffmpeg"
codesign --force -s - "$OUT/ffmpeg"   # nach strip neu (ad hoc) signieren — Apple Silicon startet sonst nichts
cp COPYING.LGPLv2.1 "$OUT/COPYING.LGPLv2.1"
cp LICENSE.md "$OUT/LICENSE.md"
echo "$FFV" > "$OUT/VERSION"
# Prüfen: LGPL, nur System-Bibliotheken, TLS da
# (kein „! befehl“: set -e greift bei verneinten Befehlen nicht)
bad() { echo "FEHL: $*"; exit 1; }
"$OUT/ffmpeg" -hide_banner -L > "$OUT/license.txt" 2>&1
grep -q "Lesser General Public License" "$OUT/license.txt" || bad "keine LGPL"
if "$OUT/ffmpeg" -hide_banner -buildconf 2>&1 | grep -q -e "--enable-gpl" -e "--enable-nonfree"; then bad "GPL/nonfree"; fi
otool -L "$OUT/ffmpeg" > "$OUT/otool.txt"
if grep -v -e "^$OUT/ffmpeg:" -e "/usr/lib/" -e "/System/Library/" "$OUT/otool.txt" | grep -q .; then cat "$OUT/otool.txt"; bad "fremde Bibliothek"; fi
"$OUT/ffmpeg" -hide_banner -protocols 2>/dev/null | grep -qw tls || bad "kein TLS"
echo "ffmpeg $FFV $ARCH ok"
