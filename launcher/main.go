// AllMyPrinters Agent für macOS — Startprogramm (09.12.2026, User: „wir bauen den Mac-Agent so wie von dir vorgeschlagen“).
// Läuft als launchd-Dienst (/Library/LaunchDaemons/com.allmyprinters.agent.plist, UserName = Mac-Benutzer), eingerichtet von
// mac/install.sh. Dienste, die launchd startet, dürfen laut Apple TN3179 ohne Nachfrage ins Heimnetz (Agenten im Benutzerkontext nicht).
// Aufgaben wie das Windows-Startprogramm, nur ohne Menüleiste: Agent (node + Agent-Dateien) starten und überwachen, Neustart nach
// Absturz, Mac wach halten, solange gedruckt wird (caffeinate), Agent-Updates selbst laden (signierte Versionsliste, Ed25519).
// Bau: mac/build.sh (GOOS=darwin, CGO_ENABLED=0; der Go-Linker signiert arm64 selbst ad hoc). Ohne fremde Pakete.
package main

import (
	"archive/zip"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var (
	version     = "dev" // -ldflags "-X main.version=…"
	pubKeyB64   = ""    // -ldflags "-X main.pubKeyB64=…" (Ed25519, 32 Byte, base64) — ohne Schlüssel keine Updates
	manifestURL = "https://allmyprinters.com/download/mac/latest.json"
)

var (
	rtDir, baseDir, logDir, port string
	mu                           sync.Mutex
	proc                         *exec.Cmd
	quitting                     bool
	restartCh                    = make(chan struct{}, 1)
	curApp                       string
)

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--version" {
		fmt.Println(version)
		return
	}
	exe, _ := os.Executable()
	if r, err := filepath.EvalSymlinks(exe); err == nil {
		exe = r
	}
	rtDir = filepath.Dir(exe)
	home, _ := os.UserHomeDir()
	baseDir = env("AMP_HOME", filepath.Join(home, "Library", "Application Support", "AllMyPrinters"))
	logDir = env("AMP_LOGS", filepath.Join(home, "Library", "Logs", "AllMyPrinters"))
	port = env("AMP_PORT", "8090")
	if u := os.Getenv("AMP_UPDATE_URL"); strings.HasPrefix(u, "https://") || strings.HasPrefix(u, "http://127.0.0.1:") {
		manifestURL = u // Prüflauf (CI); kommt nur aus der Dienst-Datei, die root gehört
	}
	_ = os.MkdirAll(logDir, 0o755)
	_ = os.MkdirAll(filepath.Join(baseDir, "data"), 0o755)
	if lf, err := os.OpenFile(filepath.Join(logDir, "launcher.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644); err == nil {
		log.SetOutput(lf)
	}
	// Nur ein Startprogramm (Sperre auf eine Datei; fällt mit dem Prozess)
	lk, err := os.OpenFile(filepath.Join(baseDir, "launcher.lock"), os.O_CREATE|os.O_RDWR, 0o644)
	if err == nil && syscall.Flock(int(lk.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		log.Printf("läuft schon — Ende")
		fmt.Fprintln(os.Stderr, "AllMyPrinters Agent läuft schon: http://localhost:"+port)
		return
	}
	log.Printf("Start %s, Laufzeit %s, Daten %s, Port %s", version, rtDir, baseDir, port)
	sig := make(chan os.Signal, 2)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP, syscall.SIGUSR1)
	go func() {
		for s := range sig {
			if s == syscall.SIGUSR1 { // install.sh / von Hand: gleich nach Updates sehen
				go func() {
					v, err := checkUpdate()
					log.Printf("Update (von Hand): %q %v", v, err)
				}()
				continue
			}
			log.Printf("Signal %v — Agent beenden", s)
			mu.Lock()
			quitting = true
			mu.Unlock()
			stopAgent(5 * time.Second)
			os.Exit(0)
		}
	}()
	go updater()
	go keepAwake()
	supervise()
}

// ── Agent starten und überwachen ─────────────────────────────────────────────────────────────────
// Agent-Ordner: der neueste gültige unter <Daten>/app/<version> (Updates) oder der mitinstallierte (Laufzeit/app)
func pickApp() string {
	best, bestV := filepath.Join(rtDir, "app"), appVersion(filepath.Join(rtDir, "app"))
	ents, _ := os.ReadDir(filepath.Join(baseDir, "app"))
	for _, e := range ents {
		d := filepath.Join(baseDir, "app", e.Name())
		if v := appVersion(d); e.IsDir() && !strings.HasSuffix(e.Name(), ".tmp") && v != "" && newer(v, bestV) {
			best, bestV = d, v
		}
	}
	return best
}

func appVersion(dir string) string {
	b, err := os.ReadFile(filepath.Join(dir, "package.json"))
	if err != nil {
		return ""
	}
	var p struct{ Version string }
	if json.Unmarshal(b, &p) != nil || !exists(filepath.Join(dir, "src", "server.js")) {
		return ""
	}
	return p.Version
}

func supervise() {
	backoff := []time.Duration{2 * time.Second, 5 * time.Second, 15 * time.Second, 60 * time.Second}
	fails := 0
	for {
		mu.Lock()
		if quitting {
			mu.Unlock()
			return
		}
		curApp = pickApp()
		app := curApp
		mu.Unlock()
		started := time.Now()
		err := runAgent(app)
		mu.Lock()
		q := quitting
		mu.Unlock()
		if q {
			select {} // Signal-Routine beendet den Prozess
		}
		select {
		case <-restartCh: // gewollter Neustart (Update)
			fails = 0
			continue
		default:
		}
		if time.Since(started) > 5*time.Minute {
			fails = 0
		}
		w := backoff[min(fails, len(backoff)-1)]
		fails++
		log.Printf("Agent beendet (%v), Neustart in %v", err, w)
		time.Sleep(w)
	}
}

func runAgent(app string) error {
	node := filepath.Join(rtDir, "node", "bin", "node")
	cmd := exec.Command(node, filepath.Join(app, "src", "server.js"))
	cmd.Dir = app
	ff := filepath.Join(rtDir, "ffmpeg")
	cmd.Env = append(os.Environ(),
		"AMP_DATA="+filepath.Join(baseDir, "data"), "AMP_PORT="+port, "AMP_LANG="+env("AMP_LANG", "en"),
		"AMP_FFMPEG="+filepath.Join(ff, "ffmpeg"), "AMP_PLATFORM=mac",
		"PATH="+ff+":/usr/bin:/bin:/usr/sbin:/sbin") // spawn('ffmpeg') findet die mitgelieferte
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} // eigene Prozessgruppe: node + ffmpeg zusammen beenden
	lw := newLogWriter(filepath.Join(logDir, "agent.log"))
	defer lw.Close()
	cmd.Stdout, cmd.Stderr = lw, lw
	killStale()
	if err := cmd.Start(); err != nil {
		return err
	}
	_ = os.WriteFile(pidFile(), []byte(strconv.Itoa(cmd.Process.Pid)), 0o644)
	mu.Lock()
	proc = cmd
	mu.Unlock()
	log.Printf("Agent %s gestartet (pid %d)", appVersion(app), cmd.Process.Pid)
	err := cmd.Wait()
	mu.Lock()
	proc = nil
	mu.Unlock()
	// Reste der Gruppe (ffmpeg) mitnehmen
	_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	return err
}

// Wurde das Startprogramm hart beendet (launchd nach Zeitablauf), läuft node in seiner eigenen Prozessgruppe weiter und hält den
// Port — beim nächsten Start diese Gruppe beenden (nur wenn die gemerkte pid noch ein node ist)
func pidFile() string { return filepath.Join(baseDir, "agent.pid") }

func killStale() {
	b, err := os.ReadFile(pidFile())
	if err != nil {
		return
	}
	pid, _ := strconv.Atoi(strings.TrimSpace(string(b)))
	if pid <= 1 || syscall.Kill(pid, 0) != nil {
		return
	}
	out, _ := exec.Command("/bin/ps", "-o", "comm=", "-p", strconv.Itoa(pid)).Output()
	if !strings.HasSuffix(strings.TrimSpace(string(out)), "node") {
		return
	}
	log.Printf("alter Agent (pid %d) läuft noch — beenden", pid)
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	for i := 0; i < 25 && syscall.Kill(pid, 0) == nil; i++ {
		time.Sleep(200 * time.Millisecond)
	}
	_ = syscall.Kill(-pid, syscall.SIGKILL)
}

// stopAgent: erst freundlich (der Agent speichert), nach wait hart — die ganze Prozessgruppe
func stopAgent(wait time.Duration) {
	mu.Lock()
	p := proc
	mu.Unlock()
	if p == nil || p.Process == nil {
		return
	}
	pid := p.Process.Pid
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	for t := time.Now(); time.Since(t) < wait; time.Sleep(200 * time.Millisecond) {
		mu.Lock()
		gone := proc == nil
		mu.Unlock()
		if gone {
			return
		}
	}
	_ = syscall.Kill(-pid, syscall.SIGKILL)
}

func healthPrinting() (ok bool, printing bool) {
	c := http.Client{Timeout: 3 * time.Second}
	r, err := c.Get("http://127.0.0.1:" + port + "/health")
	if err != nil {
		return false, false
	}
	defer r.Body.Close()
	var h struct{ Printing int }
	_ = json.NewDecoder(io.LimitReader(r.Body, 65536)).Decode(&h)
	return r.StatusCode == 200, h.Printing > 0
}

// ── Mac wach halten, solange gedruckt wird (Agent meldet printing in /health) ─────────────────────────────────────
// caffeinate -i verhindert den Ruhezustand bei Untätigkeit (zugeklappter Laptop ohne Bildschirm schläft trotzdem);
// -w <eigene pid>: endet spätestens mit dem Startprogramm
func keepAwake() {
	var caf *exec.Cmd
	for {
		time.Sleep(60 * time.Second)
		_, printing := healthPrinting()
		if printing && caf == nil {
			c := exec.Command("/usr/bin/caffeinate", "-i", "-w", strconv.Itoa(os.Getpid()))
			if c.Start() == nil {
				caf = c
				go func() { _ = c.Wait() }()
				log.Printf("Wach halten: an")
			}
		} else if !printing && caf != nil {
			_ = caf.Process.Kill()
			caf = nil
			log.Printf("Wach halten: aus")
		}
	}
}

// ── Updates: signierte Versionsliste → Agent-ZIP prüfen, auspacken, neu starten ────────────────────────────────────
// latest.json = {"payload": base64(JSON), "sig": base64(Ed25519 über die payload-Bytes)}
// payload = {"product":"agent-mac","version":"0.25.3","zip":"https://…/agent-0.25.3.zip","sha256":"…","size":123}
type manifest struct {
	Product, Version, Zip, Sha256 string
	Size                          int64
}

func updater() {
	d := 2 * time.Minute
	if s, err := strconv.Atoi(os.Getenv("AMP_UPDATE_DELAY")); err == nil && s >= 5 {
		d = time.Duration(s) * time.Second
	}
	time.Sleep(d)
	for {
		if v, err := checkUpdate(); err != nil {
			log.Printf("Update: %v", err)
		} else if v != "" {
			log.Printf("Update installiert: %s", v)
		}
		time.Sleep(6 * time.Hour)
	}
}

var updMu sync.Mutex

// Version wird Ordnername (base/app/<v>) → nur Ziffern und Punkte
var verRe = regexp.MustCompile(`^\d{1,5}(\.\d{1,9}){2,3}$`)

func checkUpdate() (string, error) {
	updMu.Lock()
	defer updMu.Unlock()
	pub, err := base64.StdEncoding.DecodeString(pubKeyB64)
	if err != nil || len(pub) != ed25519.PublicKeySize {
		return "", errors.New("kein Update-Schlüssel")
	}
	c := http.Client{Timeout: 30 * time.Second}
	u := manifestURL // ?t=: an zwischengespeicherten Kopien (Cloudflare) vorbei
	if !strings.Contains(u, "?") {
		u += fmt.Sprintf("?t=%d", time.Now().Unix()/600)
	}
	r, err := c.Get(u)
	if err != nil {
		return "", err
	}
	defer r.Body.Close()
	if r.StatusCode != 200 {
		return "", fmt.Errorf("Versionsliste HTTP %d", r.StatusCode)
	}
	var envl struct{ Payload, Sig string }
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&envl); err != nil {
		return "", err
	}
	pl, err1 := base64.StdEncoding.DecodeString(envl.Payload)
	sig, err2 := base64.StdEncoding.DecodeString(envl.Sig)
	if err1 != nil || err2 != nil || !ed25519.Verify(ed25519.PublicKey(pub), pl, sig) {
		return "", errors.New("Signatur der Versionsliste ungültig")
	}
	var m manifest
	if err := json.Unmarshal(pl, &m); err != nil || m.Product != "agent-mac" || !verRe.MatchString(m.Version) || !(strings.HasPrefix(m.Zip, "https://") || strings.HasPrefix(m.Zip, "http://127.0.0.1:")) {
		return "", errors.New("Versionsliste unbrauchbar")
	}
	mu.Lock()
	cur := appVersion(curApp)
	mu.Unlock()
	if !newer(m.Version, cur) {
		return "", nil
	}
	dst := filepath.Join(baseDir, "app", m.Version)
	if appVersion(dst) != m.Version {
		if err := fetchApp(m, dst); err != nil {
			return "", err
		}
	}
	log.Printf("Update %s → %s, Neustart", cur, m.Version)
	select {
	case restartCh <- struct{}{}:
	default:
	}
	stopAgent(10 * time.Second)
	go cleanupOld(m.Version, cur)
	return m.Version, nil
}

func fetchApp(m manifest, dst string) error {
	c := http.Client{Timeout: 10 * time.Minute}
	r, err := c.Get(m.Zip)
	if err != nil {
		return err
	}
	defer r.Body.Close()
	if r.StatusCode != 200 {
		return fmt.Errorf("ZIP HTTP %d", r.StatusCode)
	}
	tmpZip := dst + ".zip.tmp"
	_ = os.MkdirAll(filepath.Dir(dst), 0o755)
	f, err := os.Create(tmpZip)
	if err != nil {
		return err
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(r.Body, 200<<20))
	f.Close()
	defer os.Remove(tmpZip)
	if err != nil {
		return err
	}
	if m.Size > 0 && n != m.Size || !strings.EqualFold(hex.EncodeToString(h.Sum(nil)), m.Sha256) {
		return errors.New("ZIP-Prüfsumme falsch")
	}
	tmpDir := dst + ".tmp"
	_ = os.RemoveAll(tmpDir)
	if err := unzip(tmpZip, tmpDir); err != nil {
		return err
	}
	if appVersion(tmpDir) != m.Version {
		_ = os.RemoveAll(tmpDir)
		return errors.New("ZIP enthält eine andere Version")
	}
	_ = os.RemoveAll(dst)
	return os.Rename(tmpDir, dst)
}

func unzip(src, dst string) error {
	z, err := zip.OpenReader(src)
	if err != nil {
		return err
	}
	defer z.Close()
	base := filepath.Clean(dst) + string(os.PathSeparator)
	for _, f := range z.File {
		p := filepath.Join(dst, filepath.FromSlash(f.Name))
		if !strings.HasPrefix(filepath.Clean(p)+string(os.PathSeparator), base) && filepath.Clean(p) != filepath.Clean(dst) {
			return errors.New("ungültiger Pfad im ZIP")
		}
		if f.FileInfo().IsDir() {
			_ = os.MkdirAll(p, 0o755)
			continue
		}
		if f.Mode()&os.ModeSymlink != 0 {
			return errors.New("Verknüpfung im ZIP")
		}
		_ = os.MkdirAll(filepath.Dir(p), 0o755)
		rc, err := f.Open()
		if err != nil {
			return err
		}
		out, err := os.Create(p)
		if err != nil {
			rc.Close()
			return err
		}
		_, err = io.Copy(out, io.LimitReader(rc, 100<<20))
		out.Close()
		rc.Close()
		if err != nil {
			return err
		}
	}
	return nil
}

// Alte Agent-Versionen weg — die aktuelle und die vorige bleiben (Rückfall)
func cleanupOld(keep ...string) {
	time.Sleep(30 * time.Second)
	ents, _ := os.ReadDir(filepath.Join(baseDir, "app"))
	vs := []string{}
	for _, e := range ents {
		if e.IsDir() && !strings.HasSuffix(e.Name(), ".tmp") {
			vs = append(vs, e.Name())
		}
	}
	sort.Slice(vs, func(i, j int) bool { return newer(vs[i], vs[j]) })
	for i, v := range vs {
		if i >= 2 && v != keep[0] && (len(keep) < 2 || v != keep[1]) {
			_ = os.RemoveAll(filepath.Join(baseDir, "app", v))
		}
	}
}

// newer: a > b für Versionen wie 0.10.2
func newer(a, b string) bool {
	if b == "" {
		return a != ""
	}
	pa, pb := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < max(len(pa), len(pb)); i++ {
		x, y := 0, 0
		if i < len(pa) {
			x, _ = strconv.Atoi(pa[i])
		}
		if i < len(pb) {
			y, _ = strconv.Atoi(pb[i])
		}
		if x != y {
			return x > y
		}
	}
	return false
}

// ── Kleinkram ────────────────────────────────────────────────────────────────────────────────────
func exists(p string) bool { _, err := os.Stat(p); return err == nil }

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

// Protokoll mit Größengrenze: über 5 MB wird agent.log zu agent.1.log
type logWriter struct {
	mu   sync.Mutex
	path string
	f    *os.File
	n    int64
}

func newLogWriter(p string) *logWriter {
	w := &logWriter{path: p}
	w.open()
	return w
}

func (w *logWriter) open() {
	f, err := os.OpenFile(w.path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	st, _ := f.Stat()
	w.f, w.n = f, st.Size()
}

func (w *logWriter) Write(b []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.f == nil {
		return len(b), nil
	}
	if w.n > 5<<20 {
		w.f.Close()
		_ = os.Rename(w.path, strings.TrimSuffix(w.path, ".log")+".1.log")
		w.open()
		if w.f == nil {
			return len(b), nil
		}
	}
	n, err := w.f.Write(b)
	w.n += int64(n)
	return n, err
}

func (w *logWriter) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.f != nil {
		return w.f.Close()
	}
	return nil
}
