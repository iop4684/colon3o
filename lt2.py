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
    print('BODY', pg.evaluate("(document.querySelector('.translate__body')||{outerHTML:'none'}).outerHTML.replace(/<div class=\"ll-[\\s\\S]*?<\\/div>/g,'').slice(0,5000)"))
    print('SELECTS', pg.evaluate("JSON.stringify([...document.querySelectorAll('select, [data-panel], .translate__lang, [class*=dropdown], [class*=select]')].slice(0,30).map(e => e.tagName+'.'+e.className+'#'+e.id+' '+(e.innerText||'').replace(/\\s+/g,' ').slice(0,120)))"))
    # Try choosing the romaji translation through any visible picker.
    try:
        opts = pg.evaluate("JSON.stringify([...document.querySelectorAll('a,li,option,button')].filter(e => /romaji|romaniz|translit/i.test(e.innerText||'')).slice(0,15).map(e => [e.tagName, e.className, e.getAttribute('href') || e.getAttribute('value') || e.getAttribute('data-nid') || '', (e.innerText||'').replace(/\\s+/g,' ').slice(0,80), [...e.attributes].map(a=>a.name+'='+a.value.slice(0,60)).join(' ')]))")
        print('ROMAJI OPTS', opts)
        el = pg.locator('[data-panel="translation"], .translate__block').nth(1)
        print('PANEL2', el.evaluate("e => e.outerHTML.replace(/<div class=\"ll-[\\s\\S]*?<\\/div>/g,'').slice(0,3000)"))
    except Exception as e:
        print('ERR', e)
    b.close()
