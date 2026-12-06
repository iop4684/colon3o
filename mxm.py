import json, re, time, unicodedata, urllib.parse, urllib.request
BASE = "https://apic-appmobile.musixmatch.com/ws/1.1/"
def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Musixmatch/2.0 CFNetwork"})
    with urllib.request.urlopen(req, timeout=20) as r: return json.loads(r.read())
tok = get(BASE + "token.get?app_id=mac-ios-v2.0&format=json")["message"]["body"]["user_token"]
def call(method, params):
    time.sleep(1.2)
    q = dict(params, app_id="mac-ios-v2.0", usertoken=tok, format="json")
    return get(BASE + method + "?" + urllib.parse.urlencode(q))["message"]
for title, artist in [("ツギハギスタッカート", "toa"), ("Strobe Light", "椎名もた"), ("ヒッチコック", "ヨルシカ")]:
    m = call("track.search", {"q_track": title, "q_artist": artist, "page_size": 10, "s_track_rating": "desc"})
    print("\n=====", title, artist, m.get("header", {}).get("status_code"))
    for t in [x["track"] for x in (m.get("body") or {}).get("track_list") or []]:
        tr = call("crowd.track.translations.get", {"commontrack_id": t["commontrack_id"], "selected_language": "en"})
        n = len((tr.get("body") or {}).get("translations_list") or [])
        print(" ", t["commontrack_id"], t["track_name"], "/", t["artist_name"], "| lyrics", t.get("has_lyrics"), "| en items", n, "| length", t.get("track_length"))
    m = call("track.search", {"q_track": title, "page_size": 10, "s_track_rating": "desc"})
    print("  title-only:", [(x["track"]["commontrack_id"], x["track"]["artist_name"]) for x in (m.get("body") or {}).get("track_list") or []][:10])
