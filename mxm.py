import json, time, unicodedata, urllib.parse, urllib.request
BASE = "https://apic-appmobile.musixmatch.com/ws/1.1/"
def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Musixmatch/2.0 CFNetwork"})
    with urllib.request.urlopen(req, timeout=20) as r: return json.loads(r.read())
tok = get(BASE + "token.get?app_id=mac-ios-v2.0&format=json")["message"]["body"]["user_token"]
def call(method, params):
    time.sleep(1.2)
    q = dict(params, app_id="mac-ios-v2.0", usertoken=tok, format="json")
    return get(BASE + method + "?" + urllib.parse.urlencode(q))["message"]
def key(s): return "".join(c for c in unicodedata.normalize("NFKC", s).lower() if c.isalnum())
for title, artist in [("ツギハギスタッカート", "toa"), ("ツギハギスタッカート", "とあ")]:
    m = call("matcher.track.get", {"q_track": title, "q_artist": artist})
    t = (m.get("body") or {}).get("track")
    if not t: print(title, "no match", m.get("header")); continue
    ct, tid = t["commontrack_id"], t["track_id"]
    print("\n=====", t["track_name"], "/", t["artist_name"], "ct", ct, "richsync", t.get("has_richsync"))
    s = call("track.subtitle.get", {"commontrack_id": ct, "subtitle_format": "mxm"})
    sb = ((s.get("body") or {}).get("subtitle") or {}).get("subtitle_body") or "[]"
    lines = [l["text"] for l in json.loads(sb)]
    print("subtitle lines", len(lines))
    for lang in ["en", "rj"]:
        for extra in [{}, {"page_size": 200}, {"page": 2}]:
            m = call("crowd.track.translations.get", dict({"commontrack_id": ct, "selected_language": lang}, **extra))
            b = m.get("body") or {}
            lst = b.get("translations_list") or []
            keys = {key(i["translation"].get("subtitle_matched_line") or i["translation"].get("matched_line") or "") for i in lst}
            covered = sum(1 for l in lines if l.strip() and key(l) in keys)
            print(f" {lang} {extra}: items {len(lst)} covered {covered}/{sum(1 for l in lines if l.strip())} header {json.dumps(m.get('header'))[:150]} bodykeys {list(b.keys())}")
        if lang == "rj":
            m = call("crowd.track.translations.get", {"commontrack_id": ct, "selected_language": "rj"})
            for i in (m.get("body") or {}).get("translations_list") or []:
                tr = i["translation"]
                if any(w in (tr.get("matched_line") or "") for w in ["痛い", "気づかない", "捨てちゃえば"]):
                    print("   rj:", tr.get("matched_line"), "=>", tr.get("description"))
        if lang == "en":
            m = call("crowd.track.translations.get", {"commontrack_id": ct, "selected_language": "en"})
            lst = (m.get("body") or {}).get("translations_list") or []
            ks = {key(i["translation"].get("subtitle_matched_line") or i["translation"].get("matched_line") or ""): i["translation"] for i in lst}
            for l in lines:
                if l.strip() and key(l) not in ks: print("   missing:", l)
            for i in lst: print("   en:", i["translation"].get("subtitle_matched_line") or i["translation"].get("matched_line"), "=>", i["translation"].get("description"))
            if lst: print("   sample:", json.dumps({k: lst[-1]["translation"].get(k) for k in ["matched_line","subtitle_matched_line","snippet","description","position"]}, ensure_ascii=False)[:300])
