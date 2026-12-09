import json, re, sys
from playwright.sync_api import sync_playwright
READ = open('read.js').read()
DIAG = open('diag.js').read()
UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
with sync_playwright() as p:
    b = p.webkit.launch()
    pg = b.new_page(user_agent=UA, viewport={'width': 390, 'height': 844}, is_mobile=True, has_touch=True)
    def dump(tag):
        print('=====', tag, pg.url, pg.title())
        print(pg.evaluate(DIAG))
        print('READ', pg.evaluate(READ)[:500])
    pg.goto('https://lyricstranslate.com/en/yoasobi-yoru-ni-kakeru-lyrics.html', wait_until='domcontentloaded', timeout=60000)
    pg.wait_for_timeout(5000)
    dump('song page')
    pg.click('.js-song-translit')
    pg.wait_for_timeout(5000)
    dump('after translit button')
    print('TL', pg.evaluate("(document.querySelector('#song-transliteration')||{outerHTML:'none'}).outerHTML.slice(0,4000)"))
    print('SB', pg.evaluate("(document.querySelector('#song-body')||{outerHTML:'none'}).outerHTML.slice(0,1500)"))
    print('TBODY', pg.evaluate("(document.querySelector('.translate__body')||{outerHTML:'none'}).outerHTML.replace(/<lite-youtube[\\s\\S]*$/,'').length"))
    b.close()
