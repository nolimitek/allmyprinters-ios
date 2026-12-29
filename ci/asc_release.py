#!/usr/bin/env python3
"""App-Store-Veröffentlichung über die API (28.11.2026, User hat „0.24.0 live + 0.24.13“ gewählt). Nur mit store/release.json, jede Stufe einzeln:
  release  freigegebene Version veröffentlichen (nur genau release.json['release'] im Zustand PENDING_DEVELOPER_RELEASE) — nicht rückgängig zu machen
  update   neue Version anlegen, Neuigkeiten je Sprache, Build anhängen — reicht nicht ein
  submit   diese Version zur Prüfung einreichen
  betaclose  externe TestFlight-Gruppe schließen (Link aus, Gruppe löschen)"""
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
    # Beschreibung + Stichwörter aus store/meta.json (release.json „texts“: true; 11.12.2026: NFC aus der iPhone-App entfernt)
    if c.get('texts'):
        meta = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'store', 'meta.json'), encoding='utf-8'))
        for L, m in meta['locales'].items():
            if L not in have: errors.append(f'Sprache {L} fehlt (Texte)'); continue
            st, j = req('PATCH', f"/appStoreVersionLocalizations/{have[L]['id']}", {'data': {'type': 'appStoreVersionLocalizations', 'id': have[L]['id'], 'attributes': {'description': m['description'], 'keywords': m['keywords']}}})
            ok(f"Beschreibung + Stichwörter {L} ({len(m['description'])}/{len(m['keywords'])} Zeichen)", st, j)
    # Prüfer-Kontakt: von der alten Version übernehmen, falls Apple ihn nicht mitgenommen hat (nie ausgeben)
    st, a = req('GET', f"/appStoreVersions/{v['id']}/appStoreReviewDetail")
    if not (st == 200 and a.get('data') and a['data']['attributes'].get('contactPhone')):
        st, o = req('GET', f"/appStoreVersions/{old['id']}/appStoreReviewDetail")
        at = {k: x for k, x in o['data']['attributes'].items() if x is not None}
        if a.get('data'): st, j = req('PATCH', f"/appStoreReviewDetails/{a['data']['id']}", {'data': {'type': 'appStoreReviewDetails', 'id': a['data']['id'], 'attributes': at}})
        else: st, j = req('POST', '/appStoreReviewDetails', {'data': {'type': 'appStoreReviewDetails', 'attributes': at, 'relationships': {'appStoreVersion': rel('appStoreVersions', v['id'])}}})
        ok('Prüfer-Hinweise übernommen', st, j)
    else: print('OK   Prüfer-Hinweise von Apple übernommen', flush=True)
    # neue Prüfer-Hinweise (release.json „reviewNotes“), Kontakt bleibt wie übernommen
    if c.get('reviewNotes'):
        st, a = req('GET', f"/appStoreVersions/{v['id']}/appStoreReviewDetail")
        if st == 200 and a.get('data'):
            st, j = req('PATCH', f"/appStoreReviewDetails/{a['data']['id']}", {'data': {'type': 'appStoreReviewDetails', 'id': a['data']['id'], 'attributes': {'notes': c['reviewNotes']}}})
            ok(f"Prüfer-Hinweise neu ({len(c['reviewNotes'])} Zeichen)", st, j)
        else: errors.append('Prüfer-Hinweise: keine Angaben zur Prüfung an der Version')
    attach_build({'version': c['version'], 'build': c['build']}, v)

def sub_versions():
    """Fassungen der Abo-Gruppe und beider Abos, die eingereicht werden (29.12.2026): [(Name, Feld, Typ, id, Zustand)]; None = nicht lesbar"""
    c = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'store', 'subs.json'), encoding='utf-8')); out = []
    subs, e = get_all(f"/subscriptionGroups/{c['group']}/subscriptions?limit=50")
    if subs is None or {x['attributes']['productId'] for x in subs} != set(c['subs']): print('FEHL Abos nicht wie erwartet', e, flush=True); return None
    src = [('Gruppe', 'subscriptionGroupVersion', f"/subscriptionGroups/{c['group']}/versions")] + [(x['attributes']['productId'], 'subscriptionVersion', f"/subscriptions/{x['id']}/versions") for x in subs]
    for name, field, path in src:
        l, e = get_all(path + '?limit=50')
        if l is None: print(f'FEHL Fassungen {name}: {e}', flush=True); return None
        print(f'     {name}:', [x['attributes'].get('state') for x in l], flush=True)
        l = [x for x in l if x['attributes'].get('state') in ('PREPARE_FOR_SUBMISSION', 'READY_FOR_REVIEW')]
        if len(l) != 1: print(f'FEHL {name}: {len(l)} offene Fassungen statt einer', flush=True); return None
        out.append((name, field, field + 's', l[0]['id'], l[0]['attributes'].get('state')))
    return out

def add_subs(sid):
    """Erstes Abo muss zusammen mit der App-Version eingereicht werden. True nur, wenn danach alle vier Einträge in der Einreichung stehen."""
    want = sub_versions()
    if not want: return False
    for name, field, typ, vid, stt in want:
        st, j = req('POST', '/reviewSubmissionItems', {'data': {'type': 'reviewSubmissionItems', 'relationships': {'reviewSubmission': rel('reviewSubmissions', sid), field: rel(typ, vid)}}})
        print(f'     {name} in die Einreichung: {st} {etext(j) if st >= 300 else ""}', flush=True)   # 409 = evtl. schon drin → unten zählt der Bestand
    st, j = req('GET', f'/reviewSubmissions/{sid}/items?include=appStoreVersion,subscriptionVersion,subscriptionGroupVersion&limit=50')
    if st != 200: print('FEHL Einträge nicht lesbar', st, etext(j), flush=True); return False
    have = {(((r or {}).get('data')) or {}).get('id') for x in j.get('data', []) for r in (x.get('relationships') or {}).values()}
    miss = [n for n, _, _, vid, _ in want if vid not in have]
    print(f"     Einträge in der Einreichung: {len(j.get('data', []))}, fehlt: {miss or 'nichts'}", flush=True)
    return not miss and len(j.get('data', [])) == len(want) + 1

def submit(c):
    v = find(c['version'])
    if not v or state(v) not in EDITABLE: errors.append('keine einreichbare Version'); print('FEHL', v and state(v)); return
    st, b = req('GET', f"/appStoreVersions/{v['id']}/build")
    if (b.get('data') or {}).get('attributes', {}).get('version') != c['build']: errors.append('falscher Build'); print('FEHL falscher Build'); return
    # nach einer Ablehnung (Einreichung UNRESOLVED_ISSUES): dieselbe Einreichung erneut abschicken (11.12.2026)
    st, j = req('GET', f'/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&filter[state]=UNRESOLVED_ISSUES')
    for un in (j.get('data') or []) if st == 200 else []:
        st2, j2 = req('PATCH', f"/reviewSubmissions/{un['id']}", {'data': {'type': 'reviewSubmissions', 'id': un['id'], 'attributes': {'submitted': True}}})
        if st2 == 200:
            print(f"OK   Einreichung mit offenen Problemen erneut abgeschickt", flush=True); time.sleep(10); print('     Zustand', state(find(c['version'])), flush=True); return
        print(f'     erneut abschicken ging nicht: {st2} {etext(j2)} – versuche neue Einreichung', flush=True)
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
    if c.get('withSubs') and not add_subs(sub['id']):
        errors.append('Abos nicht vollständig in der Einreichung – NICHT abgeschickt, Entwurf bleibt liegen'); return
    st, j = req('PATCH', f"/reviewSubmissions/{sub['id']}", {'data': {'type': 'reviewSubmissions', 'id': sub['id'], 'attributes': {'submitted': True}}})
    ok(f"Version {c['version']} zur Prüfung eingereicht", st, j); time.sleep(10); print('     Zustand', state(find(c['version'])), flush=True)

def resubmit(c):
    """Nach Ablehnung erneut einreichen (11.12.2026, 0.26.5 Prüfung 2.1): abgelehnte Einträge der Einreichung UNRESOLVED_ISSUES als erledigt
    markieren (resolved), dann abschicken. Leere Einreichungen READY_FOR_REVIEW (aus dem Fehlversuch) danach schließen."""
    v = find(c['version'])
    if not v or state(v) not in EDITABLE: errors.append('keine einreichbare Version'); print('FEHL', v and state(v)); return
    st, b = req('GET', f"/appStoreVersions/{v['id']}/build")
    if (b.get('data') or {}).get('attributes', {}).get('version') != c['build']: errors.append('falscher Build'); print('FEHL falscher Build'); return
    st, j = req('GET', f'/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&filter[state]=UNRESOLVED_ISSUES')
    uns = (j.get('data') or []) if st == 200 else []
    print('     Einreichungen mit offenen Problemen:', len(uns), flush=True)
    done = False
    for un in uns:
        st, it = req('GET', f"/reviewSubmissions/{un['id']}/items?include=appStoreVersion")
        for x in (it.get('data') or []) if st == 200 else []:
            sv = ((x.get('relationships') or {}).get('appStoreVersion') or {}).get('data') or {}
            print(f"     Eintrag {x['attributes'].get('state')} · Version {'0.26.5 (diese)' if sv.get('id') == v['id'] else sv.get('id')}", flush=True)
            if x['attributes'].get('state') == 'REJECTED' and sv.get('id') == v['id']:
                st2, j2 = req('PATCH', f"/reviewSubmissionItems/{x['id']}", {'data': {'type': 'reviewSubmissionItems', 'id': x['id'], 'attributes': {'resolved': True}}})
                ok('Abgelehnten Eintrag als erledigt markiert', st2, j2)
        st2, j2 = req('PATCH', f"/reviewSubmissions/{un['id']}", {'data': {'type': 'reviewSubmissions', 'id': un['id'], 'attributes': {'submitted': True}}})
        done = ok(f"Version {c['version']} erneut zur Prüfung eingereicht", st2, j2) or done
    st, j = req('GET', f'/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&filter[state]=READY_FOR_REVIEW')
    for r in (j.get('data') or []) if st == 200 else []:
        st, it = req('GET', f"/reviewSubmissions/{r['id']}/items")
        if st == 200 and not it.get('data'):
            st2, j2 = req('PATCH', f"/reviewSubmissions/{r['id']}", {'data': {'type': 'reviewSubmissions', 'id': r['id'], 'attributes': {'canceled': True}}})
            ok('Leere Einreichung aus dem Fehlversuch geschlossen', st2, j2)
    time.sleep(10); print('     Zustand', state(find(c['version'])), flush=True)

def cancel(c):
    """Laufende Prüfung zurückziehen (11.12.2026, User: U1-Druckstart-Fehler in 0.26.5 → neuer Build): Einreichung WAITING_FOR_REVIEW
    bzw. IN_REVIEW mit dieser Version auf canceled; danach steht die Version auf DEVELOPER_REJECTED (wieder änderbar)."""
    v = find(c['version'])
    if not v: errors.append('Version fehlt'); return
    print('     Zustand vorher', state(v), flush=True)
    n = 0
    for sst in ('WAITING_FOR_REVIEW', 'IN_REVIEW'):
        st, j = req('GET', f'/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&filter[state]={sst}')
        for r in (j.get('data') or []) if st == 200 else []:
            st2, j2 = req('PATCH', f"/reviewSubmissions/{r['id']}", {'data': {'type': 'reviewSubmissions', 'id': r['id'], 'attributes': {'canceled': True}}})
            if ok(f'Einreichung ({sst}) zurückgezogen', st2, j2): n += 1
    if not n: print('     keine laufende Einreichung gefunden', flush=True)
    for _ in range(20):
        time.sleep(15); s_ = state(find(c['version'])); print('     Zustand', s_, flush=True)
        if s_ in EDITABLE: return
    errors.append('Version nach dem Zurückziehen nicht änderbar')

def beta(c):
    """Build in die externe TestFlight-Gruppe + Beta-Prüfung (30.11.2026, User: „reiche Testflight ein“). Gibt keine Testerdaten aus."""
    b = None
    for k in range(40):
        st, j = req('GET', f'/builds?filter[app]={APP_ID}&filter[preReleaseVersion.version]={c["version"]}&sort=-uploadedDate&limit=5')
        b = next((x for x in (j.get('data', []) if st == 200 else []) if x['attributes'].get('version') == c['build'] and x['attributes'].get('processingState') == 'VALID'), None)
        if b: break
        print('     warte auf Build', c['build'], flush=True); time.sleep(30)
    if not b: errors.append('Build nicht da'); print('FEHL Build nicht da'); return
    have, _ = get_all(f"/builds/{b['id']}/betaBuildLocalizations")
    have = {x['attributes']['locale']: x for x in have or []}
    for L, txt in c['whatsNew'].items():
        if L in have: st, j = req('PATCH', f"/betaBuildLocalizations/{have[L]['id']}", {'data': {'type': 'betaBuildLocalizations', 'id': have[L]['id'], 'attributes': {'whatsNew': txt}}})
        else: st, j = req('POST', '/betaBuildLocalizations', {'data': {'type': 'betaBuildLocalizations', 'attributes': {'locale': L, 'whatsNew': txt}, 'relationships': {'build': rel('builds', b['id'])}}})
        ok(f'TestFlight-Text {L}', st, j)
    gs, e = get_all(f'/apps/{APP_ID}/betaGroups')
    g = next((x for x in gs or [] if x['attributes'].get('name') == c['betaGroup'] and not x['attributes'].get('isInternalGroup')), None)
    if not g: errors.append('Gruppe fehlt'); print('FEHL Gruppe', c['betaGroup'], 'nicht gefunden', len(gs or [])); return
    st, j = req('POST', f"/betaGroups/{g['id']}/relationships/builds", {'data': [{'type': 'builds', 'id': b['id']}]})
    ok(f"Build {c['build']} in Gruppe {c['betaGroup']}", st, j, (200, 201, 204, 409))
    st, j = req('POST', '/betaAppReviewSubmissions', {'data': {'type': 'betaAppReviewSubmissions', 'relationships': {'build': rel('builds', b['id'])}}})
    ok('Beta-Prüfung eingereicht', st, j, (200, 201, 409, 422))
    print('     Antwort:', st, etext(j) if st >= 400 else '', flush=True)
    st, j = req('GET', f"/builds/{b['id']}/buildBetaDetail")
    print('     extern:', (j.get('data') or {}).get('attributes', {}).get('externalBuildState') if st == 200 else st, flush=True)

def betaclose(c):
    """Externe TestFlight-Gruppe schließen (04.12.2026, User: „ja schließe die Testergruppe“ – App ist überall im App Store):
    öffentlichen Link aus, Gruppe löschen. Builds, interne Gruppe und App-Store-Versionen bleiben. Gibt keine Testerdaten aus (Repo öffentlich)."""
    gs, e = get_all(f'/apps/{APP_ID}/betaGroups')
    if gs is None: errors.append('Gruppen nicht lesbar'); print('FEHL Gruppen nicht lesbar', e); return
    ext = [x for x in gs if not x['attributes'].get('isInternalGroup')]
    print('     externe Gruppen:', len(ext), '· interne bleiben:', len(gs) - len(ext), flush=True)
    for g in ext:
        n = g['attributes'].get('name')
        if g['attributes'].get('publicLinkEnabled'):
            st, j = req('PATCH', f"/betaGroups/{g['id']}", {'data': {'type': 'betaGroups', 'id': g['id'], 'attributes': {'publicLinkEnabled': False}}})
            ok(f'Öffentlicher Link aus ({n})', st, j)
        st, j = req('DELETE', f"/betaGroups/{g['id']}")
        ok(f'Gruppe {n} gelöscht', st, j, (200, 204))

if __name__ == '__main__':
    mode, out = sys.argv[1], sys.argv[2]; os.makedirs(out, exist_ok=True)
    c = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'store', 'release.json'), encoding='utf-8'))
    {'release': release, 'cancel': cancel, 'update': update, 'submit': submit, 'resubmit': resubmit, 'beta': beta, 'betaclose': betaclose}[mode](c)
    R = inspect(); R['fehler'] = errors
    json.dump(R, open(os.path.join(out, 'inspect.json'), 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
    print(f'{len(errors)} FEHLER: {errors}' if errors else 'ALLES OK'); sys.exit(1 if errors else 0)
