import json, time, urllib.parse, urllib.request
BASE = "https://apic-appmobile.musixmatch.com/ws/1.1/"
def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Musixmatch/2.0 CFNetwork"})
    with urllib.request.urlopen(req, timeout=20) as r: return json.loads(r.read())
b = get(BASE + "token.get?app_id=mac-ios-v2.0&format=json")["message"]["body"]; tok = b["user_token"]
def call(method, params):
    time.sleep(1.2)
    q = dict(params, app_id="mac-ios-v2.0", usertoken=tok, format="json")
    m = get(BASE + method + "?" + urllib.parse.urlencode(q))["message"]
    return m.get("header", {}), m.get("body")
def summary(h, b):
    s = json.dumps(b, ensure_ascii=False) if b else str(b)
    return f"status={h.get('status_code')} hint={h.get('hint')} available={h.get('available')} body={s[:300]}"
for title, artist in [("ヒッチコック","ヨルシカ"), ("怪物","YOASOBI"), ("普通に歳をとるコトすら","椎名もた")]:
    h, body = call("matcher.track.get", {"q_track": title, "q_artist": artist})
    t = body["track"]; ct, tid = t["commontrack_id"], t["track_id"]
    print("\n=====", title, "ct", ct, "track", tid, "lang?", t.get("track_lang"), "has_lyrics", t.get("has_lyrics"), "has_subtitles", t.get("has_subtitles"))
    for lang in ["rj", "en"]:
        for params in [{"commontrack_id": ct}, {"track_id": tid}, {"commontrack_id": ct, "part": "user"}]:
            h, b = call("crowd.track.translations.get", dict(params, selected_language=lang))
            n = len((b or {}).get("translations_list") or []) if isinstance(b, dict) else 0
            print(" crowd", lang, list(params), "->", h.get("status_code"), "items", n, "" if n else summary(h, b)[:200])
        for m in ["track.lyrics.translation.get", "track.subtitle.translation.get"]:
            h, b = call(m, {"track_id": tid, "selected_language": lang, "commontrack_id": ct})
            print(" ", m, lang, "->", summary(h, b)[:220])
    # languages Musixmatch lists for this track
    h, b = call("track.get", {"commontrack_id": ct, "part": "lyrics_translation_status"})
    tr = (b or {}).get("track", {}) if isinstance(b, dict) else {}
    print(" translation status:", json.dumps(tr.get("track_lyrics_translation_status"), ensure_ascii=False)[:400])
