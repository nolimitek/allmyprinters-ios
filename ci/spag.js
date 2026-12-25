// Fehldruck-Erkennung im installierten Mac-Agenten (25.12.2026): Modell wie beim Nutzer von Obico laden, rechnen, Prozess beenden.
//   node ci/spag.js <app-ordner> <ffmpeg>        spag.jpg ist ein selbst gezeichnetes Knäuel, kein fremdes Bild.
'use strict';
const fs = require('fs'), os = require('os'), path = require('path'), http = require('http'), { execFileSync } = require('child_process');
const [, , APP, FF] = process.argv; process.env.AMP_PLATFORM = 'mac'; process.env.AMP_FFMPEG = FF; process.env.PATH = path.dirname(FF) + ':/usr/bin:/bin:/usr/sbin:/sbin';   // wie launcher/main.go
 process.env.AMP_TEST = '1'; process.env.AMP_AI_EVERY = '0';
const D = fs.mkdtempSync(path.join(os.tmpdir(), 'spag-')), img = fs.readFileSync(path.join(__dirname, 'spag.jpg')), sleep = ms => new Promise(r => setTimeout(r, ms));
let bad = 0; const ok = (c, m) => { console.log((c ? 'OK   ' : 'FEHL ') + 'Erkennung: ' + m); if (!c) bad++; };
const kids = () => execFileSync('ps', ['-axo', 'pid,ppid,rss,args']).toString().split('\n').filter(l => l.includes('spaghetti-worker') && +l.trim().split(/\s+/)[1] === process.pid).map(l => l.trim().split(/\s+/));
(async () => {
  const cam = http.createServer((q, a) => a.end(img)); await new Promise(r => cam.listen(0, '127.0.0.1', r));
  const { createWatch } = require(path.join(APP, 'src', 'watch.js')), notes = [];
  const w = createWatch({ dataDir: D, AMP: { db: { printers: [{ id: 'p1', name: 'Test' }] }, api: async a => a === 'amp_cam' ? { sources: [{ kind: 'snap', url: `http://127.0.0.1:${cam.address().port}/c.jpg` }] } : {} }, notify: e => notes.push(e), port: 1, log: () => {} });
  let s = (await w.handle('watch_get')).ai.own; ok(s && s.use && s.state === 'none' && s.plat === 'mac', 'eingebaut, noch nichts geladen'); if (!s) process.exit(1);
  const t = Date.now(); await w.handle('watch_save', { ai: { on: true } });
  do { await sleep(1000); s = (await w.handle('watch_get')).ai.own; } while (!['ready', 'error'].includes(s.state) && Date.now() - t < 300e3);
  ok(s.state === 'ready', `Modell geladen und geprüft (${Math.round((Date.now() - t) / 1000)} s ${s.err})`);
  let r = await w.handle('watch_test'); const ms = []; for (let i = 0; i < 4; i++) ms.push((await w.handle('watch_test')).ms); ok(r.ok, `rechnet, ms je Bild: ${ms.join(' ')} ${r.err || ''}`);
  const d = await w.own.detect(img), top = Math.max(0, ...d.map(x => x[1])); ok(d.length > 0 && Math.abs(top - (+process.env.SOLL || top)) < 0.03 && top > 0.15, `Knäuel erkannt: ${d.length} Treffer, höchster Wert ${top}`);
  await w.aiTick([{ id: 'p1', name: 'Test', online: true, busy: true, job: { id: 'j' } }]); const run = (await w.handle('watch_get')).printers[0].run; ok(run && run.n === 1 && !run.err, 'Kamerabild eines laufenden Drucks bewertet');
  const k = kids(); ok(k.length === 1, `ein eigener Prozess (${k[0] ? Math.round(k[0][2] / 1024) : 0} MB)`); process.kill(+k[0][0], 'SIGKILL'); await sleep(500); r = await w.handle('watch_test'); ok(r.ok && kids().length === 1, 'hart beendet → neuer rechnet weiter');
  await w.handle('watch_save', { ai: { on: false } }); await sleep(1000); ok(!kids().length, 'ausgeschaltet → Prozess weg'); fs.rmSync(D, { recursive: true, force: true }); process.exit(bad ? 1 : 0);
})().catch(e => { console.log('FEHL Erkennung: ' + e.stack); process.exit(2); });
