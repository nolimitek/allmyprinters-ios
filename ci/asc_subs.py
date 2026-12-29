#!/usr/bin/env python3
"""Namen und Beschreibungen der Abos eintragen (store/subs.json), danach alles zurücklesen. Reicht nichts ein. Preise und Länder werden nur gelesen."""
import hashlib, json, os, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import asc_store as s

def upsert(kind, ptype, pid, listpath, want):
    have, e = s.get_all(listpath)
    if have is None: s.ok('lesen ' + kind, *e); return
    by = {h['attributes']['locale']: h for h in have}
    for loc, a in want.items():
        h = by.get(loc)
        if h and all(h['attributes'].get(k) == v for k, v in a.items()): print('=    ' + kind, loc, flush=True); continue
        if h: st, j = s.req('PATCH', f"/{kind}/{h['id']}", {'data': {'type': kind, 'id': h['id'], 'attributes': a}})
        else: st, j = s.req('POST', f'/{kind}', {'data': {'type': kind, 'attributes': {'locale': loc, **a},
                            'relationships': {ptype[0]: {'data': {'type': ptype[1], 'id': pid}}}}})
        s.ok(f'{kind} {loc}', st, j)

def shot(name, sid, path):
    """Bild der Kaufseite für die Prüfung (sehen nur die Prüfer). Schon da = nichts tun"""
    st, j = s.req('GET', f'/subscriptions/{sid}/appStoreReviewScreenshot')
    d = j.get('data') if st == 200 else None
    if d and ((d['attributes'].get('assetDeliveryState') or {}).get('state')) in ('COMPLETE', 'UPLOAD_COMPLETE'): print('=    Bild', name, flush=True); return
    if d: s.ok('altes Bild weg ' + name, *s.req('DELETE', f"/subscriptionAppStoreReviewScreenshots/{d['id']}"))
    b = open(path, 'rb').read()
    st, j = s.req('POST', '/subscriptionAppStoreReviewScreenshots', {'data': {'type': 'subscriptionAppStoreReviewScreenshots',
        'attributes': {'fileName': 'paywall.png', 'fileSize': len(b)}, 'relationships': {'subscription': {'data': {'type': 'subscriptions', 'id': sid}}}}})
    if not s.ok('Bild angelegt ' + name, st, j): return
    d = j['data']
    for o in d['attributes']['uploadOperations']:
        st, j = s.req(o['method'], '', raw=b[o['offset']:o['offset'] + o['length']], url=o['url'], headers={h['name']: h['value'] for h in o['requestHeaders']})
        s.ok('Bild hochgeladen ' + name, st, j)
    st, j = s.req('PATCH', f"/subscriptionAppStoreReviewScreenshots/{d['id']}", {'data': {'type': 'subscriptionAppStoreReviewScreenshots', 'id': d['id'],
        'attributes': {'uploaded': True, 'sourceFileChecksum': hashlib.md5(b).hexdigest()}}})
    s.ok('Bild fertig ' + name, st, j)

def main():
    out = sys.argv[2]; os.makedirs(out, exist_ok=True)
    c = json.load(open('store/subs.json')); gid = c['group']
    for p in c['subs'].values():
        for loc, n in p.items(): assert len(n) <= 30 and len(c['desc'][loc]) <= 45, (loc, n)
    subs, e = s.get_all(f'/subscriptionGroups/{gid}/subscriptions?limit=50')
    if subs is None: s.ok('Abos lesen', *e); sys.exit(1)
    ids = {x['attributes']['productId']: x['id'] for x in subs}
    if set(ids) != set(c['subs']): print('FEHL andere Abos als erwartet:', sorted(ids)); sys.exit(1)
    upsert('subscriptionGroupLocalizations', ('subscriptionGroup', 'subscriptionGroups'), gid,
           f'/subscriptionGroups/{gid}/subscriptionGroupLocalizations?limit=50', {l: {'name': c['groupName']} for l in c['desc']})
    for pid, names in c['subs'].items():
        upsert('subscriptionLocalizations', ('subscription', 'subscriptions'), ids[pid],
               f'/subscriptions/{ids[pid]}/subscriptionLocalizations?limit=50', {l: {'name': n, 'description': c['desc'][l]} for l, n in names.items()})
    for pid in c['subs']: shot(pid, ids[pid], 'store/subs/review.png')
    time.sleep(45)
    print('--- zurückgelesen')
    g, _ = s.get_all(f'/subscriptionGroups/{gid}/subscriptionGroupLocalizations?limit=50')
    for x in g or []: print('Gruppe', x['attributes']['locale'], x['attributes']['name'])
    subs, _ = s.get_all(f'/subscriptionGroups/{gid}/subscriptions?limit=50')
    for x in subs or []:
        a = x['attributes']; print(a['productId'], a.get('state'), a.get('subscriptionPeriod'), 'Stufe', a.get('groupLevel'), 'Familie', a.get('familySharable'))
        l, _ = s.get_all(f"/subscriptions/{x['id']}/subscriptionLocalizations?limit=50")
        for y in l or []: print('  ', y['attributes']['locale'], '|', y['attributes']['name'], '|', y['attributes'].get('description'))
        st, j = s.req('GET', f"/subscriptions/{x['id']}/prices?filter[territory]=AUT&include=subscriptionPricePoint")
        print('   Preis AT', [i['attributes'].get('customerPrice') for i in j.get('included', []) if i['type'] == 'subscriptionPricePoints'] if st == 200 else (st, s.etext(j)))
    sys.exit(1 if s.errors else 0)
main()
