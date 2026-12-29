# Je iOS-Laufzeit ein iPhone für die Kauf-Prüfung: „<Version> <UDID>“, älteste zuerst; fehlt eines, wird es angelegt
import json, subprocess
def sc(*a): return subprocess.check_output(['xcrun', 'simctl', *a], text=True)
rts = [r for r in json.loads(sc('list', 'runtimes', '-j'))['runtimes'] if r.get('isAvailable') and 'iOS-' in r['identifier']]
dev = json.loads(sc('list', 'devices', 'available', '-j'))['devices']
for r in sorted(rts, key=lambda r: [int(x) for x in r['version'].split('.')]):
    l = [d for d in dev.get(r['identifier'], []) if d['name'].startswith('iPhone') and 'Duo' not in d['name']]
    if l: u = l[-1]['udid']
    else:
        t = [t for t in r.get('supportedDeviceTypes', []) if t.get('productFamily') == 'iPhone' and 'Duo' not in t['name']]
        if not t: continue
        u = sc('create', 'Kauf ' + r['version'], t[-1]['identifier'], r['identifier']).strip()
    print(r['version'], u)
