#!/bin/sh
# AllMyPrinters Agent für macOS — Installation, Aktualisierung und Entfernen (09.12.2026)
#
#   Installieren / aktualisieren:   curl -fsSL https://allmyprinters.com/mac | sh
#   Entfernen (Daten bleiben):      curl -fsSL https://allmyprinters.com/mac | sh -s -- --uninstall
#   Entfernen samt Daten:           curl -fsSL https://allmyprinters.com/mac | sh -s -- --uninstall --purge
#   Anderer Port:                   curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh
#
# Was passiert: Startprogramm + Node.js + FFmpeg (LGPL) + Agent nach ~/Library/Application Support/AllMyPrinters/runtime,
# Daten in …/AllMyPrinters/data, Protokolle in ~/Library/Logs/AllMyPrinters. Dienst /Library/LaunchDaemons/com.allmyprinters.agent.plist
# (läuft als dein Benutzer, startet mit dem Mac, auch ohne Anmeldung; Dienste von launchd dürfen ins Heimnetz, Apple TN3179) —
# dafür fragt macOS einmal nach deinem Passwort. Verknüpfung „AllMyPrinters Agent“ in /Applications öffnet die Oberfläche im Browser.
# Voraussetzung: macOS 13.5 (Ventura) oder neuer, Intel oder Apple Silicon.
set -u

main() {
  LABEL=com.allmyprinters.agent
  PLIST=/Library/LaunchDaemons/$LABEL.plist
  BASE=${AMP_MAC_BASE:-https://allmyprinters.com/download/mac}
  PORT=${AMP_PORT:-8090}
  APPSUP="$HOME/Library/Application Support/AllMyPrinters"
  RT="$APPSUP/runtime"
  LOGS="$HOME/Library/Logs/AllMyPrinters"
  LINK="/Applications/AllMyPrinters Agent.app"
  UNINSTALL=0 PURGE=0
  for a in "$@"; do
    case "$a" in
      --uninstall) UNINSTALL=1 ;;
      --purge) PURGE=1 ;;
    esac
  done
  lang_init

  [ "$(uname -s)" = Darwin ] || die "$(t nomac)"
  [ "$(id -u)" != 0 ] || die "$(t root)"
  case "$PORT" in *[!0-9]*|'') die "AMP_PORT?" ;; esac

  if [ $UNINSTALL = 1 ]; then uninstall; return; fi

  # macOS-Version (Node.js 26 braucht 13.5)
  V=$(sw_vers -productVersion 2>/dev/null || echo 0)
  MAJ=$(echo "$V" | cut -d. -f1) MIN=$(echo "$V" | cut -d. -f2)
  [ -n "$MIN" ] || MIN=0
  if [ "$MAJ" -lt 13 ] 2>/dev/null || { [ "$MAJ" -eq 13 ] && [ "$MIN" -lt 5 ]; }; then die "$(t oldmac) ($V)"; fi

  # Prozessor: Apple Silicon auch dann, wenn das Terminal unter Rosetta läuft
  ARCH=$(uname -m)
  if [ "$ARCH" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then ARCH=arm64; fi
  case "$ARCH" in arm64|x86_64) ;; *) die "$(t arch) ($ARCH)" ;; esac

  say "$(t hello)"
  TMP=$(mktemp -d /tmp/amp-mac.XXXXXX) || die "mktemp"
  trap 'rm -rf "$TMP"' EXIT INT TERM

  # Versionsliste: version <v> / <arch> <url> <sha256>
  curl -fsSL --retry 3 -o "$TMP/install.txt" "$BASE/install.txt?t=$(date +%s)" </dev/null || die "$(t dl) ($BASE/install.txt)"
  VER=$(awk '$1=="version"{print $2}' "$TMP/install.txt")
  URL=$(awk -v a="$ARCH" '$1==a{print $2}' "$TMP/install.txt")
  SUM=$(awk -v a="$ARCH" '$1==a{print $3}' "$TMP/install.txt")
  [ -n "$VER" ] && [ -n "$URL" ] && [ -n "$SUM" ] || die "$(t dl) (install.txt)"
  case "$URL" in https://*|http://127.0.0.1:*) ;; *) die "$(t dl) (url)" ;; esac

  say "$(t get) $VER ($ARCH) …"
  curl -fSL --retry 3 --progress-bar -o "$TMP/rt.tar.gz" "$URL" </dev/null || die "$(t dl) ($URL)"
  GOT=$(shasum -a 256 "$TMP/rt.tar.gz" | awk '{print $1}')
  [ "$GOT" = "$SUM" ] || die "$(t sum)"
  mkdir -p "$TMP/x" && tar -xzf "$TMP/rt.tar.gz" -C "$TMP/x" </dev/null || die "$(t sum)"
  [ -x "$TMP/x/runtime/AllMyPrinters-Agent" ] && [ -x "$TMP/x/runtime/node/bin/node" ] || die "$(t sum)"
  xattr -dr com.apple.quarantine "$TMP/x/runtime" 2>/dev/null
  "$TMP/x/runtime/node/bin/node" -e 'process.exit(0)' </dev/null >/dev/null 2>&1 || die "$(t oldmac) ($V)"

  # Ab hier Administratorrechte (Dienst einrichten)
  say "$(t sudo)"
  { sudo -v </dev/tty; } 2>/dev/null || sudo -v || die "$(t nosudo)"

  # Laufenden Dienst anhalten; ist der Port dann noch belegt, läuft dort etwas anderes (z. B. der Agent in Docker)
  WAS=0; [ -f "$PLIST" ] && WAS=1
  sudo launchctl bootout system/$LABEL </dev/null >/dev/null 2>&1
  i=0
  while curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/" </dev/null; do
    i=$((i + 1))
    # eigener Agent beendet sich in wenigen Sekunden; sonst gehört der Port jemand anderem
    if [ $WAS = 0 ] || [ $i -gt 15 ]; then die "$(t port) $PORT"; fi
    sleep 1
  done

  # Dateien tauschen (Daten in …/data und Updates in …/app bleiben)
  mkdir -p "$APPSUP" "$LOGS" || die "$APPSUP"
  rm -rf "$RT.new" "$RT.old"
  mv "$TMP/x/runtime" "$RT.new" || die "$RT"
  [ -d "$RT" ] && mv "$RT" "$RT.old"
  mv "$RT.new" "$RT" || die "$RT"
  rm -rf "$RT.old"

  # Dienst: als dieser Benutzer, startet mit dem Mac, launchd startet ihn neu, wenn er endet
  L=$LANGC
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    echo "  <key>Label</key><string>$LABEL</string>"
    echo "  <key>UserName</key><string>$(x "$(id -un)")</string>"
    echo "  <key>GroupName</key><string>$(x "$(id -gn)")</string>"
    echo "  <key>ProgramArguments</key><array><string>$(x "$RT/AllMyPrinters-Agent")</string></array>"
    echo "  <key>WorkingDirectory</key><string>$(x "$APPSUP")</string>"
    echo '  <key>EnvironmentVariables</key><dict>'
    echo "    <key>HOME</key><string>$(x "$HOME")</string>"
    echo "    <key>AMP_HOME</key><string>$(x "$APPSUP")</string>"
    echo "    <key>AMP_LOGS</key><string>$(x "$LOGS")</string>"
    echo "    <key>AMP_PORT</key><string>$PORT</string>"
    echo "    <key>AMP_LANG</key><string>$L</string>"
    [ -n "${AMP_UPDATE_URL:-}" ] && echo "    <key>AMP_UPDATE_URL</key><string>$(x "$AMP_UPDATE_URL")</string>"
    [ -n "${AMP_UPDATE_DELAY:-}" ] && echo "    <key>AMP_UPDATE_DELAY</key><string>$(x "$AMP_UPDATE_DELAY")</string>"
    # nur Prüfläufe (CI): nicht zählen, keine Fernverbindung, kein Push
    for k in AMP_PING AMP_REMOTE AMP_PUSH AMP_PLAN; do
      eval "v=\${$k:-}"; [ -n "$v" ] && echo "    <key>$k</key><string>$(x "$v")</string>"
    done
    echo '  </dict>'
    echo '  <key>RunAtLoad</key><true/>'
    echo '  <key>KeepAlive</key><true/>'
    echo '  <key>ThrottleInterval</key><integer>10</integer>'
    echo "  <key>StandardOutPath</key><string>$(x "$LOGS/launchd.log")</string>"
    echo "  <key>StandardErrorPath</key><string>$(x "$LOGS/launchd.log")</string>"
    echo '</dict></plist>'
  } > "$TMP/agent.plist"
  plutil -lint "$TMP/agent.plist" >/dev/null || die "plist"
  sudo install -m 644 -o root -g wheel "$TMP/agent.plist" "$PLIST" </dev/null || die "$PLIST"
  sudo launchctl enable system/$LABEL </dev/null >/dev/null 2>&1
  sudo launchctl bootstrap system "$PLIST" </dev/null || die "$(t start) $LOGS"

  say "$(t wait)"
  i=0
  until curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/health" </dev/null; do
    i=$((i + 1)); [ $i -gt 60 ] && die "$(t start) $LOGS/agent.log"
    sleep 1
  done

  # Verknüpfung in /Applications (Launchpad, Spotlight): öffnet nur die Oberfläche im Browser
  osacompile -o "$TMP/AllMyPrinters Agent.app" -e "open location \"http://localhost:$PORT\"" </dev/null >/dev/null 2>&1 &&
    { [ -f "$RT/icon.png" ] && sips -s format icns "$RT/icon.png" --out "$TMP/AllMyPrinters Agent.app/Contents/Resources/applet.icns" >/dev/null 2>&1; true; } &&
    codesign --force --deep -s - "$TMP/AllMyPrinters Agent.app" >/dev/null 2>&1 &&
    sudo rm -rf "$LINK" && sudo ditto "$TMP/AllMyPrinters Agent.app" "$LINK" </dev/null && sudo chown -R "$(id -un)" "$LINK"

  VNOW=$(curl -fs --max-time 3 "http://127.0.0.1:$PORT/health" </dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
  say ""
  say "✓ $(t done) ${VNOW:-$VER}"
  say "  $(t open) http://localhost:$PORT"
  say "  $(t logs) $LOGS"
  say "  $(t rm) curl -fsSL https://allmyprinters.com/mac | sh -s -- --uninstall"
  [ -n "${AMP_NO_OPEN:-}" ] || open "http://localhost:$PORT" </dev/null >/dev/null 2>&1
  return 0
}

uninstall() {
  say "$(t sudo_rm)"
  { sudo -v </dev/tty; } 2>/dev/null || sudo -v || die "$(t nosudo)"
  sudo launchctl bootout system/$LABEL </dev/null >/dev/null 2>&1
  sudo rm -f "$PLIST"
  sudo rm -rf "$LINK"
  rm -rf "$RT" "$RT.new" "$RT.old" "$APPSUP/app" "$APPSUP/launcher.lock"
  if [ $PURGE = 1 ]; then rm -rf "$APPSUP" "$LOGS"; say "✓ $(t gone_all)"; else say "✓ $(t gone) $APPSUP/data"; fi
}

say() { printf '%s\n' "$*"; }
die() { printf '✗ %s\n' "$*" >&2; exit 1; }
# XML-Text für die Dienst-Datei
x() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

lang_init() {
  LANGC=$(defaults read -g AppleLanguages 2>/dev/null | tr -d ' "(),' | grep -m1 . | cut -c1-2)
  case "$LANGC" in de|en|fr|es|it|nl) ;; *) LANGC=en ;; esac
}

# Texte in 6 Sprachen
t() {
  case "$LANGC:$1" in
    de:hello) echo "AllMyPrinters Agent für macOS wird eingerichtet." ;;
    en:hello) echo "Setting up AllMyPrinters Agent for macOS." ;;
    fr:hello) echo "Installation d’AllMyPrinters Agent pour macOS." ;;
    es:hello) echo "Instalando AllMyPrinters Agent para macOS." ;;
    it:hello) echo "Installazione di AllMyPrinters Agent per macOS." ;;
    nl:hello) echo "AllMyPrinters Agent voor macOS wordt ingesteld." ;;
    de:get) echo "Lade Version" ;; en:get) echo "Downloading version" ;; fr:get) echo "Téléchargement de la version" ;;
    es:get) echo "Descargando la versión" ;; it:get) echo "Download della versione" ;; nl:get) echo "Versie downloaden" ;;
    de:sudo) echo "Für den Hintergrunddienst fragt macOS jetzt nach deinem Mac-Passwort (bei der Eingabe erscheinen keine Zeichen)." ;;
    en:sudo) echo "macOS will now ask for your Mac password to set up the background service (nothing appears while you type)." ;;
    fr:sudo) echo "macOS va demander le mot de passe de ton Mac pour installer le service en arrière-plan (rien ne s’affiche pendant la saisie)." ;;
    es:sudo) echo "macOS te pedirá ahora la contraseña de tu Mac para instalar el servicio en segundo plano (no se ve nada al escribir)." ;;
    it:sudo) echo "macOS ora chiede la password del Mac per installare il servizio in background (mentre scrivi non compare nulla)." ;;
    nl:sudo) echo "macOS vraagt nu om het wachtwoord van je Mac om de achtergronddienst in te stellen (tijdens het typen zie je niets)." ;;
    de:sudo_rm) echo "Zum Entfernen des Hintergrunddienstes fragt macOS nach deinem Mac-Passwort (bei der Eingabe erscheinen keine Zeichen)." ;;
    en:sudo_rm) echo "macOS will ask for your Mac password to remove the background service (nothing appears while you type)." ;;
    fr:sudo_rm) echo "macOS va demander le mot de passe de ton Mac pour supprimer le service en arrière-plan (rien ne s’affiche pendant la saisie)." ;;
    es:sudo_rm) echo "macOS te pedirá la contraseña de tu Mac para quitar el servicio en segundo plano (no se ve nada al escribir)." ;;
    it:sudo_rm) echo "macOS chiede la password del Mac per rimuovere il servizio in background (mentre scrivi non compare nulla)." ;;
    nl:sudo_rm) echo "macOS vraagt om het wachtwoord van je Mac om de achtergronddienst te verwijderen (tijdens het typen zie je niets)." ;;
    de:wait) echo "Agent startet …" ;; en:wait) echo "Starting agent …" ;; fr:wait) echo "Démarrage de l’agent …" ;;
    es:wait) echo "Iniciando el agente …" ;; it:wait) echo "Avvio dell’agente …" ;; nl:wait) echo "Agent start …" ;;
    de:done) echo "Fertig – AllMyPrinters Agent läuft:" ;; en:done) echo "Done – AllMyPrinters Agent is running:" ;;
    fr:done) echo "Terminé – AllMyPrinters Agent fonctionne :" ;; es:done) echo "Listo: AllMyPrinters Agent está en marcha:" ;;
    it:done) echo "Fatto – AllMyPrinters Agent è attivo:" ;; nl:done) echo "Klaar – AllMyPrinters Agent draait:" ;;
    de:open) echo "Öffnen:     " ;; en:open) echo "Open:       " ;; fr:open) echo "Ouvrir :    " ;;
    es:open) echo "Abrir:      " ;; it:open) echo "Apri:       " ;; nl:open) echo "Openen:     " ;;
    de:logs) echo "Protokolle: " ;; en:logs) echo "Logs:       " ;; fr:logs) echo "Journaux :  " ;;
    es:logs) echo "Registros:  " ;; it:logs) echo "Registri:   " ;; nl:logs) echo "Logboeken:  " ;;
    de:rm) echo "Entfernen:  " ;; en:rm) echo "Uninstall:  " ;; fr:rm) echo "Supprimer : " ;;
    es:rm) echo "Desinstalar:" ;; it:rm) echo "Rimuovere:  " ;; nl:rm) echo "Verwijderen:" ;;
    de:nomac) echo "Dieses Skript ist nur für macOS. Für Linux, NAS und Raspberry Pi gibt es den Agenten mit Docker: https://allmyprinters.com/de/pc/" ;;
    *:nomac) echo "This script is for macOS only. For Linux, NAS and Raspberry Pi use the Docker agent: https://allmyprinters.com/en/pc/" ;;
    de:root) echo "Bitte ohne sudo starten – das Skript fragt selbst nach dem Passwort, wenn es nötig ist." ;;
    fr:root) echo "Lance le script sans sudo : il demandera lui-même le mot de passe si nécessaire." ;;
    es:root) echo "Ejecuta el script sin sudo: pedirá la contraseña él mismo cuando haga falta." ;;
    it:root) echo "Avvia lo script senza sudo: chiederà la password da solo quando serve." ;;
    nl:root) echo "Start het script zonder sudo – het vraagt zelf om het wachtwoord als dat nodig is." ;;
    *:root) echo "Please run without sudo – the script asks for the password itself when needed." ;;
    de:oldmac) echo "Der Agent braucht macOS 13.5 (Ventura) oder neuer. Alternative: Agent mit Docker auf einem anderen Gerät." ;;
    fr:oldmac) echo "L’agent nécessite macOS 13.5 (Ventura) ou plus récent. Alternative : l’agent avec Docker sur un autre appareil." ;;
    es:oldmac) echo "El agente necesita macOS 13.5 (Ventura) o posterior. Alternativa: el agente con Docker en otro dispositivo." ;;
    it:oldmac) echo "L’agente richiede macOS 13.5 (Ventura) o successivo. Alternativa: l’agente con Docker su un altro dispositivo." ;;
    nl:oldmac) echo "De agent heeft macOS 13.5 (Ventura) of nieuwer nodig. Alternatief: de agent met Docker op een ander apparaat." ;;
    *:oldmac) echo "The agent needs macOS 13.5 (Ventura) or later. Alternative: run the agent with Docker on another device." ;;
    de:arch) echo "Unbekannter Prozessor" ;; *:arch) echo "Unknown processor" ;;
    de:dl) echo "Download fehlgeschlagen – Internetverbindung prüfen und erneut versuchen" ;;
    fr:dl) echo "Échec du téléchargement – vérifie la connexion Internet et réessaie" ;;
    es:dl) echo "La descarga falló: comprueba la conexión a Internet y vuelve a intentarlo" ;;
    it:dl) echo "Download non riuscito – controlla la connessione a Internet e riprova" ;;
    nl:dl) echo "Download mislukt – controleer de internetverbinding en probeer het opnieuw" ;;
    *:dl) echo "Download failed – check your internet connection and try again" ;;
    de:sum) echo "Die geladene Datei ist beschädigt – bitte erneut versuchen" ;;
    fr:sum) echo "Le fichier téléchargé est endommagé – réessaie" ;;
    es:sum) echo "El archivo descargado está dañado: vuelve a intentarlo" ;;
    it:sum) echo "Il file scaricato è danneggiato – riprova" ;;
    nl:sum) echo "Het gedownloade bestand is beschadigd – probeer het opnieuw" ;;
    *:sum) echo "The downloaded file is damaged – please try again" ;;
    de:nosudo) echo "Ohne Administratorrechte lässt sich der Dienst nicht einrichten (Benutzer muss Administrator sein)." ;;
    fr:nosudo) echo "Sans droits d’administrateur, le service ne peut pas être installé (l’utilisateur doit être administrateur)." ;;
    es:nosudo) echo "Sin derechos de administrador no se puede instalar el servicio (el usuario debe ser administrador)." ;;
    it:nosudo) echo "Senza diritti di amministratore il servizio non si può installare (l’utente deve essere amministratore)." ;;
    nl:nosudo) echo "Zonder beheerdersrechten kan de dienst niet worden ingesteld (gebruiker moet beheerder zijn)." ;;
    *:nosudo) echo "The service cannot be set up without administrator rights (the user must be an administrator)." ;;
    de:port) echo "Ein anderes Programm (z. B. der Agent in Docker) belegt schon den Port – Docker-Agent beenden oder anderen Port wählen: curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh –" ;;
    fr:port) echo "Un autre programme (p. ex. l’agent dans Docker) utilise déjà le port – arrête l’agent Docker ou choisis un autre port : curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh –" ;;
    es:port) echo "Otro programa (p. ej. el agente en Docker) ya usa el puerto: detén el agente de Docker o elige otro puerto: curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh –" ;;
    it:port) echo "Un altro programma (ad es. l’agente in Docker) usa già la porta – ferma l’agente Docker o scegli un’altra porta: curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh –" ;;
    nl:port) echo "Een ander programma (bijv. de agent in Docker) gebruikt de poort al – stop de Docker-agent of kies een andere poort: curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh –" ;;
    *:port) echo "Another program (e.g. the agent in Docker) is already using the port – stop the Docker agent or choose another port: curl -fsSL https://allmyprinters.com/mac | AMP_PORT=8091 sh –" ;;
    de:start) echo "Der Agent startet nicht – Protokoll:" ;; fr:start) echo "L’agent ne démarre pas – journal :" ;;
    es:start) echo "El agente no arranca. Registro:" ;; it:start) echo "L’agente non si avvia – registro:" ;;
    nl:start) echo "De agent start niet – logboek:" ;; *:start) echo "The agent does not start – log:" ;;
    de:gone) echo "AllMyPrinters Agent entfernt. Deine Daten bleiben in" ;; fr:gone) echo "AllMyPrinters Agent supprimé. Tes données restent dans" ;;
    es:gone) echo "AllMyPrinters Agent desinstalado. Tus datos siguen en" ;; it:gone) echo "AllMyPrinters Agent rimosso. I tuoi dati restano in" ;;
    nl:gone) echo "AllMyPrinters Agent verwijderd. Je gegevens blijven in" ;; *:gone) echo "AllMyPrinters Agent removed. Your data stays in" ;;
    de:gone_all) echo "AllMyPrinters Agent samt Daten entfernt." ;; fr:gone_all) echo "AllMyPrinters Agent et ses données supprimés." ;;
    es:gone_all) echo "AllMyPrinters Agent y sus datos desinstalados." ;; it:gone_all) echo "AllMyPrinters Agent e i dati rimossi." ;;
    nl:gone_all) echo "AllMyPrinters Agent en gegevens verwijderd." ;; *:gone_all) echo "AllMyPrinters Agent and its data removed." ;;
    *) echo "$1" ;;
  esac
}

# Erst ganz geladen, dann ausgeführt (curl | sh bricht sonst bei halbem Download mitten im Skript ab)
main "$@"
