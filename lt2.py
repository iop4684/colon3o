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
    reqs = []
    pg.on('response', lambda r: reqs.append((r.request.method, r.url, r.status, r.request.resource_type)))
    before = pg.evaluate("document.querySelectorAll('*').length")
    pg.locator('.js-song-translit').first.tap()
    pg.wait_for_timeout(8000)
    print('AFTER TAP elements', before, '->', pg.evaluate("document.querySelectorAll('*').length"), 'll', pg.evaluate("document.querySelectorAll('[class*=\"ll-\"]').length"))
    for r in reqs:
        if r[3] in ('xhr', 'fetch', 'document'): print('REQ', r)
    print('NEWLL', pg.evaluate("JSON.stringify([...document.querySelectorAll('[class*=\"ll-\"]')].slice(-6).map(e => { const a=[]; let x=e; while (x && a.length<7) { a.push(x.tagName+'#'+x.id+'.'+(x.getAttribute('class')||'').slice(0,50)); x=x.parentElement; } return [e.innerText.slice(0,40), a.join(' < ')]; }))"))
    print('MODAL', pg.evaluate("JSON.stringify([...document.querySelectorAll('[class*=modal],[class*=popup],[class*=colorbox],#cboxContent,[class*=translit]')].map(e => e.tagName+'#'+e.id+'.'+(e.getAttribute('class')||'')+' '+(e.innerText||'').replace(/\\s+/g,' ').slice(0,150)))"))
    print('LINKS', pg.evaluate("JSON.stringify([...document.querySelectorAll('.js-translit-link, .js-translit-original')].map(e => [...e.attributes].map(a => a.name+'='+a.value).join(' ')))"))
    print('TRLIST', pg.evaluate("JSON.stringify([...document.querySelectorAll('#translations a[href]')].slice(0,30).map(a => [a.getAttribute('href'), (a.innerText||'').replace(/\\s+/g,' ').slice(0,60)]))"))
    reqs.clear()
    pg.locator('.js-translit-link').first.tap()
    pg.wait_for_timeout(6000)
    for r in reqs:
        if r[3] in ('xhr', 'fetch', 'document'): print('REQ2', r)
    print('URL', pg.url)
    print('SB', pg.evaluate("(document.querySelector('#song-body')||{innerText:'none'}).innerText.slice(0,300)"))
    print('TL', pg.evaluate("(document.querySelector('#song-transliteration')||{outerHTML:'none'}).outerHTML.slice(0,1500)"))
    print('BLOCKS', pg.evaluate("JSON.stringify([...document.querySelectorAll('.translate__text')].map(e => e.id + ' ' + (e.getAttribute('class')||'') + ' ' + e.querySelectorAll('[class*=\"ll-\"]').length + ' ' + e.innerText.slice(0,80)))"))
    b.close()
