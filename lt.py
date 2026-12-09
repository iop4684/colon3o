import json, re, sys
from playwright.sync_api import sync_playwright

READ = open('read.js').read()
DIAG = r"""(() => {
  const q = s => document.querySelector(s);
  const ids = [...document.querySelectorAll('[id]')].map(e => e.id).filter(i => /lyric|transl|orig|ltf|song/i.test(i)).slice(0, 60);
  const ll = [...document.querySelectorAll('[class*="ll-"]')].slice(0, 12).map(e => e.tagName + '.' + e.className + ' <' + (e.parentElement && (e.parentElement.id || e.parentElement.className)) + '> ' + e.innerText.slice(0, 50));
  const ancestors = e => { const a = []; while (e && a.length < 8) { a.push(e.tagName + '#' + e.id + '.' + (e.className||'').toString().slice(0,60)); e = e.parentElement; } return a; };
  const first = q('[class*="ll-"]');
  return JSON.stringify({title: document.title, h1: (q('h1')||{}).textContent, path: location.pathname,
    hasOriginal: !!q('#original-lyrics'), hasTranslationBody: !!q('#translation-body'), ids, ll,
    firstAncestors: ancestors(first), llCount: document.querySelectorAll('[class*="ll-"]').length}, null, 1);
})()"""

UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
with sync_playwright() as p:
    b = p.webkit.launch()
    pg = b.new_page(user_agent=UA, viewport={'width': 390, 'height': 844}, is_mobile=True, has_touch=True, device_scale_factor=3)
    def go(u):
        r = pg.goto(u, wait_until='domcontentloaded', timeout=60000)
        pg.wait_for_timeout(4000)
        print('==', u, r.status if r else None, pg.title())
    go('https://lyricstranslate.com/en/site-search?query=toa%20%E3%83%84%E3%82%AE%E3%83%8F%E3%82%AE%E3%82%B9%E3%82%BF%E3%83%83%E3%82%AB%E3%83%BC%E3%83%88')
    links = pg.eval_on_selector_all('a[href]', 'as => as.map(a => [a.href, a.innerText.trim().slice(0,80)])')
    for l in links:
        if re.search(r'romaj|translit|translation', l[1], re.I): print('L', l)
    extra = [l[0] for l in links if re.search(r'romaj|translit', l[1], re.I)][:1]
    links = pg.eval_on_selector_all('a[href]', 'as => as.map(a => [a.href, a.innerText.trim().slice(0,60)])')
    urls = list(sys.argv[1:]) + extra
    song = []
    if song:
        go(song[0])
        tl = pg.eval_on_selector_all('a[href]', 'as => as.map(a => [a.href, a.innerText.trim().slice(0,60)])')
        for l in tl:
            if '-lyrics.html' in l[0] or re.search(r'romaj|translit|romaniz|english', l[0] + l[1], re.I): print('S', l)
        rom = [l[0] for l in tl if re.search(r'romaj|translit|romaniz', l[0] + l[1], re.I) and l[0].endswith('.html')]
        eng = [l[0] for l in tl if re.search(r'english', l[1], re.I) and l[0].endswith('.html') and 'translation' in l[0]]
        urls += rom[:2] + eng[:1]
    for u in urls:
        go(u)
        print(pg.evaluate(DIAG))
        print('READ', pg.evaluate(READ)[:600])
        html = pg.evaluate("(() => { const e = [...document.querySelectorAll('div,section')].find(d => /Yoru ni kakeru|\u6c88\u3080/.test(d.innerText||'') && d.querySelectorAll('*').length < 400 && /\u6c88\u3080\u3088\u3046\u306b/.test(d.innerText)); return e ? e.outerHTML.slice(0, 6000) : 'none'; })()")
        print('HTML', html[:300])
        tl = pg.eval_on_selector_all('a[href]', 'as => as.map(a => [a.href, a.innerText.trim().slice(0,60)])')
        for l in tl:
            if re.search(r'romaj|translit|romaniz', l[0] + l[1], re.I): print('T', l)
    b.close()
