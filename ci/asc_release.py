#!/usr/bin/env python3
"""App-Store-Veröffentlichung über die API (28.11.2026, User hat „0.24.0 live + 0.24.13“ gewählt). Nur mit store/release.json, jede Stufe einzeln:
  release  freigegebene Version veröffentlichen (nur genau release.json['release'] im Zustand PENDING_DEVELOPER_RELEASE) — nicht rückgängig zu machen
  update   neue Version anlegen, Neuigkeiten je Sprache, Build anhängen — reicht nicht ein
  submit   diese Version zur Prüfung einreichen"""
import json, os, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asc_store import req, ok, get_all, rel, etext, errors, APP_ID, EDITABLE, inspect, attach_build

def state(v): return v['attributes'].get('appVersionState') or v['attributes'].get('appStoreState')
def versions():
    v, e = get_all(f'/apps/{APP_ID}/appStoreVersions?filter[platform]=IOS')
    if v is None: raise SystemExit(f'Versionen nicht lesbar: {e}')
    return v
def find(n): return next((v for v in versions() if v['attributes']['versionString'] == n), None)

def release(c):
    v = find(c['release'])
    if not v: errors.append('Version fehlt'); return
    if state(v) != 'PENDING_DEVELOPER_RELEASE':
        print(f"     {c['release']} steht auf {state(v)} – nichts zu tun"); return
    st, j = req('POST', '/appStoreVersionReleaseRequests', {'data': {'type': 'appStoreVersionReleaseRequests', 'relationships': {'appStoreVersion': rel('appStoreVersions', v['id'])}}})
    ok(f"Version {c['release']} veröffentlicht", st, j)
    for _ in range(20):
        time.sleep(15); s = state(find(c['release'])); print('     Zustand', s, flush=True)
        if s in ('READY_FOR_DISTRIBUTION', 'READY_FOR_SALE'): break

def update(c):
    old = find(c['release']); v = find(c['version'])
    if not v:
        for k in range(8):
            st, j = req('POST', '/appStoreVersions', {'data': {'type': 'appStoreVersions', 'attributes': {'platform': 'IOS', 'versionString': c['version'], 'releaseType': c['releaseType'], 'copyright': c['copyright']}, 'relationships': {'app': rel('apps', APP_ID)}}})
            if st == 201: break
            print(f'     Version anlegen: {st} {etext(j)} – warte', flush=True); time.sleep(30)
        if not ok(f"Version {c['version']} angelegt", st, j): return
        v = j['data']; time.sleep(10)
    if state(v) not in EDITABLE: errors.append(f'Version nicht änderbar: {state(v)}'); return
    locs, _ = get_all(f"/appStoreVersions/{v['id']}/appStoreVersionLocalizations")
    have = {x['attributes']['locale']: x for x in locs or []}
    print('     Sprachen von Apple übernommen:', sorted(have), flush=True)
    for L, t in c['whatsNew'].items():
        if L not in have: errors.append(f'Sprache {L} fehlt'); continue
        st, j = req('PATCH', f"/appStoreVersionLocalizations/{have[L]['id']}", {'data': {'type': 'appStoreVersionLocalizations', 'id': have[L]['id'], 'attributes': {'whatsNew': t}}})
        ok(f'Neuigkeiten {L} ({len(t)} Zeichen)', st, j)
    # Prüfer-Kontakt: von der alten Version übernehmen, falls Apple ihn nicht mitgenommen hat (nie ausgeben)
    st, a = req('GET', f"/appStoreVersions/{v['id']}/appStoreReviewDetail")
    if not (st == 200 and a.get('data') and a['data']['attributes'].get('contactPhone')):
        st, o = req('GET', f"/appStoreVersions/{old['id']}/appStoreReviewDetail")
        at = {k: x for k, x in o['data']['attributes'].items() if x is not None}
        if a.get('data'): st, j = req('PATCH', f"/appStoreReviewDetails/{a['data']['id']}", {'data': {'type': 'appStoreReviewDetails', 'id': a['data']['id'], 'attributes': at}})
        else: st, j = req('POST', '/appStoreReviewDetails', {'data': {'type': 'appStoreReviewDetails', 'attributes': at, 'relationships': {'appStoreVersion': rel('appStoreVersions', v['id'])}}})
        ok('Prüfer-Hinweise übernommen', st, j)
    else: print('OK   Prüfer-Hinweise von Apple übernommen', flush=True)
    attach_build({'version': c['version'], 'build': c['build']}, v)

def submit(c):
    v = find(c['version'])
    if not v or state(v) not in EDITABLE: errors.append('keine einreichbare Version'); print('FEHL', v and state(v)); return
    st, b = req('GET', f"/appStoreVersions/{v['id']}/build")
    if (b.get('data') or {}).get('attributes', {}).get('version') != c['build']: errors.append('falscher Build'); print('FEHL falscher Build'); return
    st, j = req('GET', f'/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&filter[state]=READY_FOR_REVIEW')
    sub = (j.get('data') or [None])[0] if st == 200 else None
    if not sub:
        st, j = req('POST', '/reviewSubmissions', {'data': {'type': 'reviewSubmissions', 'attributes': {'platform': 'IOS'}, 'relationships': {'app': rel('apps', APP_ID)}}})
        if not ok('Einreichung angelegt', st, j): return
        sub = j['data']
    st, j = req('POST', '/reviewSubmissionItems', {'data': {'type': 'reviewSubmissionItems', 'relationships': {'reviewSubmission': rel('reviewSubmissions', sub['id']), 'appStoreVersion': rel('appStoreVersions', v['id'])}}})
    if not ok(f"Version {c['version']} in die Einreichung", st, j, (200, 201, 409)) or st == 409: 
        if st == 409: print('     409:', etext(j)); errors.append('Einreichen: ' + etext(j))
        return
    st, j = req('PATCH', f"/reviewSubmissions/{sub['id']}", {'data': {'type': 'reviewSubmissions', 'id': sub['id'], 'attributes': {'submitted': True}}})
    ok(f"Version {c['version']} zur Prüfung eingereicht", st, j); time.sleep(10); print('     Zustand', state(find(c['version'])), flush=True)

if __name__ == '__main__':
    mode, out = sys.argv[1], sys.argv[2]; os.makedirs(out, exist_ok=True)
    c = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'store', 'release.json'), encoding='utf-8'))
    {'release': release, 'update': update, 'submit': submit}[mode](c)
    R = inspect(); R['fehler'] = errors
    json.dump(R, open(os.path.join(out, 'inspect.json'), 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
    print(f'{len(errors)} FEHLER: {errors}' if errors else 'ALLES OK'); sys.exit(1 if errors else 0)
