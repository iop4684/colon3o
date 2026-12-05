import json, re, time, unicodedata, urllib.parse, urllib.request
BASE = "https://apic-appmobile.musixmatch.com/ws/1.1/"
def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Musixmatch/2.0 CFNetwork"})
    with urllib.request.urlopen(req, timeout=20) as r: return json.loads(r.read())
tok = None
for app in ["mac-ios-v2.0", "web-desktop-app-v1.0"]:
    try:
        b = get(BASE + f"token.get?app_id={app}&format=json")["message"]["body"]
        if b.get("user_token") and b["user_token"] != "UpgradeRequired": tok = (b["user_token"], app); break
    except Exception as e: print("token", app, e)
print("token app:", tok and tok[1])
def call(method, params):
    q = dict(params, app_id=tok[1], usertoken=tok[0], format="json")
    time.sleep(1)
    return get(BASE + method + "?" + urllib.parse.urlencode(q))["message"]
def key(s): return "".join(c for c in unicodedata.normalize("NFKC", s).lower() if c.isalnum())
def body(c):
    m = (c or {}).get("message", {})
    return m.get("body") if m.get("header", {}).get("status_code") == 200 else None
def crowd(ct, lang):
    m = call("crowd.track.translations.get", {"commontrack_id": ct, "selected_language": lang})
    lst = (m.get("body") or {}).get("translations_list") or []
    out = {}
    for it in lst:
        t = it.get("translation", {})
        orig = t.get("subtitle_matched_line") or t.get("matched_line")
        d = t.get("description")
        if orig and d and d.strip(): out[key(orig)] = d.strip()
    if lst: print(f"  raw {lang} sample:", json.dumps({k: lst[0]["translation"].get(k) for k in ["matched_line","subtitle_matched_line","description","language","selected_language"]}, ensure_ascii=False))
    return out, len(lst)
for title, artist, dur in [("普通に歳をとるコトすら","椎名もた",296), ("ヒッチコック","ヨルシカ",0), ("怪物","YOASOBI",0)]:
    print("\n=====", artist, "-", title)
    q = {"q_track": title, "q_artist": artist, "subtitle_format": "mxm"}
    if dur: q["q_duration"] = str(dur)
    m = call("macro.subtitles.get", q)
    calls = m["body"]["macro_calls"]
    tr = body(calls.get("matcher.track.get"))["track"]
    ct = str(tr["commontrack_id"]); print("match:", tr["track_name"], "/", tr["artist_name"], "richsync:", tr.get("has_richsync"), "ct:", ct)
    sub = body(calls.get("track.subtitles.get"))
    subs = sub["subtitle_list"][0]["subtitle"] if sub and sub.get("subtitle_list") else None
    lang = subs and subs.get("subtitle_language"); print("subtitle language:", lang)
    print("subtitle restricted:", subs and subs.get("restricted"), "body length:", subs and len(subs.get("subtitle_body") or ""))
    try: lines = [l["text"] for l in json.loads(subs["subtitle_body"])] if subs else []
    except Exception: lines = []
    ly = body(calls.get("track.lyrics.get"))
    ent = ly and ly.get("lyrics")
    print("plain lyrics restricted:", ent and ent.get("restricted"), "length:", ent and len(ent.get("lyrics_body") or ""))
    if not lines and ent and ent.get("lyrics_body"): lines = [l for l in ent["lyrics_body"].split("\n") if not l.startswith("*******")]
    rich = []
    if tr.get("has_richsync"):
        r = call("track.richsync.get", {"commontrack_id": ct})
        rb = (r.get("body") or {}).get("richsync", {}).get("richsync_body")
        if rb: rich = ["".join(p.get("c","") for p in l.get("l",[])) or l.get("x","") for l in json.loads(rb)]
    print("subtitle lines:", len(lines), "richsync lines:", len(rich))
    romaji, nr = crowd(ct, "r" + (lang or "j")[0])
    en, ne = crowd(ct, "en")
    print(f"romaji entries {nr} (keys {len(romaji)}), english entries {ne} (keys {len(en)})")
    shown = rich or lines
    miss_r = [l for l in shown if l.strip() and key(l) not in romaji and re.search(r"[぀-ヿ一-鿿]", l)]
    miss_e = [l for l in shown if l.strip() and key(l) not in en]
    print("lines without romaji:", len(miss_r), miss_r[:5]); print("lines without english:", len(miss_e), miss_e[:5])
    for l in shown[:12]:
        print(" |", l, "||", romaji.get(key(l)), "||", en.get(key(l)))
