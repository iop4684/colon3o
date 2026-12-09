(() => {
  const q = s => document.querySelector(s);
  const ids = [...document.querySelectorAll('[id]')].map(e => e.id).filter(i => /lyric|transl|orig|ltf|song/i.test(i)).slice(0, 60);
  const ll = [...document.querySelectorAll('[class*="ll-"]')].slice(0, 12).map(e => e.tagName + '.' + e.className + ' <' + (e.parentElement && (e.parentElement.id || e.parentElement.className)) + '> ' + e.innerText.slice(0, 50));
  const ancestors = e => { const a = []; while (e && a.length < 8) { a.push(e.tagName + '#' + e.id + '.' + (e.className||'').toString().slice(0,60)); e = e.parentElement; } return a; };
  const first = q('[class*="ll-"]');
  return JSON.stringify({title: document.title, h1: (q('h1')||{}).textContent, path: location.pathname,
    hasOriginal: !!q('#original-lyrics'), hasTranslationBody: !!q('#translation-body'), ids, ll,
    firstAncestors: ancestors(first), llCount: document.querySelectorAll('[class*="ll-"]').length}, null, 1);
})()