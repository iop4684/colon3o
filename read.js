(() => {
      const label = e => ((e.getAttribute('class') || '').match(/\bll-\d+-\d+\b/) || [])[0];
      const lines = e => e ? [...e.querySelectorAll('[class*="ll-"]')].filter(label) : [];
      let original = document.querySelector('#original-lyrics');
      let translated = document.querySelector('#translation-body');
      let inline = false;
      if (!original || !translated) {
        const romaji = document.querySelector('#song-transliteration');
        if (lines(romaji).length) {
          original = document.querySelector('#song-body');
          translated = romaji;
          inline = true;
        }
      }
      if (!original || !translated) {
        const onSongPage = !!document.querySelector('#song-body');
        return JSON.stringify({japanese: [], translation: [], romanized: false,
                               error: onSongPage ? 'songPage' : 'notTranslation'});
      }
      const byLabel = {};
      lines(translated).forEach(e => { byLabel[label(e)] = e.innerText.trim(); });
      const japanese = [], translation = [];
      lines(original).forEach(e => { japanese.push(e.innerText.trim()); translation.push(byLabel[label(e)] || ''); });
      const heading = (document.querySelector('h1') || {}).textContent || '';
      const romanized = inline || /translit|romaniz|romaji/i.test(document.title + ' ' + heading + ' ' + location.pathname);
      return JSON.stringify({japanese, translation, romanized});
    })()
