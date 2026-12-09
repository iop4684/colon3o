import json
from playwright.sync_api import sync_playwright
READ = open('read.js').read()
UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
def show(tag, pg):
    r = json.loads(pg.evaluate(READ))
    print(tag, 'error', r.get('error'), 'romanized', r['romanized'], 'lines', len(r['japanese']), 'filled', sum(1 for t in r['translation'] if t))
    for j, t in list(zip(r['japanese'], r['translation']))[:3] + list(zip(r['japanese'], r['translation']))[-2:]: print('   ', j, '|', t)
with sync_playwright() as p:
    b = p.webkit.launch()
    pg = b.new_page(user_agent=UA, viewport={'width': 390, 'height': 844}, is_mobile=True, has_touch=True)
    pg.goto('https://lyricstranslate.com/en/yoasobi-yoru-ni-kakeru-lyrics.html', wait_until='domcontentloaded', timeout=60000); pg.wait_for_timeout(4000)
    show('SONG PAGE', pg)
    pg.locator('.js-song-translit').first.tap(); pg.wait_for_timeout(4000)
    pg.locator('.js-translit-link').first.tap(); pg.wait_for_timeout(5000)
    show('SONG PAGE + TRANSLITERATION', pg)
    for u in ['https://lyricstranslate.com/en/yoru-ni-kakeru-yoru-ni-kakeru.html-1', 'https://lyricstranslate.com/en/yoru-ni-kakeru-night.html']:
        pg.goto(u, wait_until='domcontentloaded', timeout=60000); pg.wait_for_timeout(4000)
        show(u, pg)
    b.close()
