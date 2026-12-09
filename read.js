(() => {
      const label = e => ((e.className || '').match(/\bll-\d+-\d+\b/) || [])[0];
      const original = document.querySelector('#original-lyrics');
      const translated = document.querySelector('#translation-body');
      if (!original || !translated) return JSON.stringify({japanese: [], translation: [], romanized: false, error: 'notTranslation'});
      const byLabel = {};
      translated.querySelectorAll('[class*="ll-"]').forEach(e => { const l = label(e); if (l) byLabel[l] = e.innerText.trim(); });
      const japanese = [], translation = [];
      original.querySelectorAll('[class*="ll-"]').forEach(e => {
        const l = label(e); if (!l) return;
        japanese.push(e.innerText.trim()); translation.push(byLabel[l] || '');
      });
      const heading = (document.querySelector('h1') || {}).textContent || '';
      const romanized = /translit|romaniz|romaji/i.test(document.title + ' ' + heading + ' ' + location.pathname);
      return JSON.stringify({japanese, translation, romanized});
    })()
