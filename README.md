# AllMyPrinters Agent für macOS

Installieren (macOS 13.5 oder neuer, Intel oder Apple Silicon):

```sh
curl -fsSL https://allmyprinters.com/mac | sh
```

Entfernen: `curl -fsSL https://allmyprinters.com/mac | sh -s -- --uninstall` (Daten bleiben; mit `--purge` auch die Daten).

- `install.sh` – Installation als launchd-Dienst (läuft als der angemeldete Benutzer, startet mit dem Mac)
- `launcher/` – Startprogramm (Go): startet und überwacht den Agenten, lädt signierte Updates, hält den Mac während eines Drucks wach
- `ci/build-ffmpeg.sh` – Bauanleitung für das mitgelieferte FFmpeg (LGPL v2.1 oder neuer, Quelltext von ffmpeg.org)
- `ci/test.sh` – Prüflauf auf GitHub-macOS-Rechnern

https://allmyprinters.com
