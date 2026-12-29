#!/bin/bash
# Kauf-Prüfung je iOS-Laufzeit; nach jedem Schritt Zwischenstand → Zweig ci-kauf (der Mac ging am 29.12.2026 mitten im Lauf verloren)
T=$TOKEN; unset TOKEN; O=$PWD/ci-out; mkdir -p "$O"; touch "$O/ergebnis.txt"
bis() { perl -e 'alarm shift; exec @ARGV' "$@"; }   # $1 Sekunden, Rest Befehl
sag() { echo "$(date -u +%T) $* (frei: $(df -g / | awk 'NR==2{print $4}') GB)" | tee -a "$O/verlauf.txt"; }
ablegen() {   # $1 Status
  printf '%s\n' "commit $GITHUB_SHA" "lauf $GITHUB_RUN_ID" "status $1" > "$O/LAUF.txt"
  rm -rf /tmp/ab; cp -r "$O" /tmp/ab; find /tmp/ab -size +5M -delete
  ( cd /tmp/ab && git init -q -b ci-kauf && git add -A && git -c user.name=ci -c user.email=ci@users.noreply.github.com commit -qm "kauf $GITHUB_SHA" &&
    bis 60 git push -qf "https://x-access-token:$T@github.com/$GITHUB_REPOSITORY.git" ci-kauf ) > /tmp/ab.txt 2>&1 || echo "Ablegen fehlgeschlagen"
}
teste() {   # $1 Version, $2 Simulator
  sag "Test iOS $1"
  bis 300 xcrun simctl boot "$2"; bis 900 xcrun simctl bootstatus "$2" -b > /dev/null; sag "Simulator bereit"
  for K in 1 2 3 4; do   # Ende 70 = xcodebuild sieht den Simulator (noch) nicht
    bis 900 xcodebuild test-without-building -project AllMyPrinters.xcodeproj -scheme Kauf -configuration Debug \
      -destination "platform=iOS Simulator,id=$2" -destination-timeout 180 -derivedDataPath build -parallel-testing-enabled NO < /dev/null > "$O/kauf-$1.log" 2>&1
    R=$?; [ $R = 70 ] || break
    sag "Versuch $K: Simulator nicht gefunden"; xcrun simctl list devices | grep -B1 -A3 "$2" >> "$O/verlauf.txt"; ablegen laeuft; sleep 45
  done
  pkill -f 'xcodebuild test-without' ; { echo "== iOS $1 Ende $R"; grep -E "^Test [Cc]ase|error:|TEST .*(SUCC|FAIL)" "$O/kauf-$1.log" | sort -u | cut -c1-300 | head -40; } | tee -a "$O/ergebnis.txt"
  ablegen laeuft; bis 120 xcrun simctl shutdown "$2"; echo "$1" >> /tmp/fertig; ablegen laeuft
  [ $R = 0 ]
}
X=$(ls -d /Applications/Xcode_27.1*.app | sort -V | tail -1); sudo xcode-select -s "$X/Contents/Developer"
sag Start; { ls -d /Applications/Xcode*.app; bis 120 xcrun simctl list runtimes; } > "$O/laufzeiten.txt" 2>&1; ablegen laeuft
bis 400 brew install xcodegen > /tmp/brew.txt 2>&1; xcodegen generate > /dev/null || { tail -5 /tmp/brew.txt > "$O/brew.txt"; ablegen failure; exit 1; }
sag Bau
bis 1200 xcodebuild build-for-testing -project AllMyPrinters.xcodeproj -scheme Kauf -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO > /tmp/bau.log 2>&1 || { grep error: /tmp/bau.log | sort -u | head > "$O/bau.txt"; tail -5 /tmp/bau.log >> "$O/bau.txt"; ablegen failure; exit 1; }
sag "Bau fertig"; python3 ci/kauf_sims.py > "$O/sims.txt" 2>&1; ablegen laeuft; : > /tmp/fertig; GUT=
# 27.0 + 27.2 bekommen die echten Preise statt des Testkatalogs (Lauf 52537412272) → gezielt 26.2
sag "Laden 26.2"; bis 900 xcodebuild -downloadPlatform iOS -buildVersion 26.2 > /tmp/laden.txt 2>&1; echo "Ende $?" >> /tmp/laden.txt; tail -c 300 /tmp/laden.txt > "$O/laden.txt"
sag "Laden fertig"; python3 ci/kauf_sims.py > "$O/sims.txt" 2>&1; ablegen laeuft
while read -r V U; do case "$V" in 26.*) teste "$V" "$U" && { GUT=$V; break; };; esac; done < "$O/sims.txt"
sag "Ende, geht auf: ${GUT:-keiner}"; ablegen "$([ -n "$GUT" ] && echo success || echo failure)"
[ -n "$GUT" ]
