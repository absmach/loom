// Progressive enhancement only: the full handbook and chapter links work without JS.
(() => {
  const article = document.querySelector('#guide-article');
  const sections = [...article.querySelectorAll('section.level2')];
  const contents = document.querySelector('#guide-contents');
  const links = [...document.querySelectorAll('.guide-toc a')];
  const mobile = matchMedia('(max-width: 760px)');
  if (mobile.matches) contents.open = false;
  mobile.addEventListener('change', event => { contents.open = !event.matches; });
  const print = document.querySelector('#guide-print');
  print.hidden = false;
  print.addEventListener('click', () => window.print());

  const chapters = sections.map(section => ({
    id: section.id,
    title: section.querySelector('h2').textContent,
    text: section.textContent.replace(/\s+/g, ' ').trim()
  }));
  sections.forEach(section => {
    const link = document.createElement('a');
    link.className = 'chapter-link';
    link.href = `#${section.id}`;
    link.textContent = 'Link #';
    link.setAttribute('aria-label', `Link to ${section.querySelector('h2').textContent}`);
    section.append(link);
  });

  const search = document.querySelector('#guide-search');
  const input = document.querySelector('#guide-query');
  const results = document.querySelector('#guide-results');
  const status = document.querySelector('#guide-search-status');
  search.hidden = false;
  const query = () => {
    const term = input.value.trim().toLocaleLowerCase();
    results.replaceChildren();
    results.hidden = !term;
    contents.hidden = Boolean(term);
    if (!term) { status.textContent = ''; return; }
    const tokens = term.split(/\s+/);
    const matches = chapters.filter(chapter => tokens.every(token => chapter.text.toLocaleLowerCase().includes(token)))
      .sort((a, b) => Number(b.title.toLocaleLowerCase().includes(term)) - Number(a.title.toLocaleLowerCase().includes(term)));
    status.textContent = matches.length ? `${matches.length} matching chapter${matches.length === 1 ? '' : 's'}` : 'No matching chapters. Try a shorter term, such as “retry”.';
    matches.forEach(chapter => {
      const link = document.createElement('a');
      link.href = `#${chapter.id}`;
      const title = document.createElement('strong');
      title.textContent = chapter.title;
      const excerpt = document.createElement('span');
      const start = Math.max(0, chapter.text.toLocaleLowerCase().indexOf(tokens[0]) - 36);
      excerpt.textContent = `${start ? '…' : ''}${chapter.text.slice(start, start + 145)}…`;
      link.append(title, excerpt);
      results.append(link);
    });
  };
  input.addEventListener('input', query);
  input.addEventListener('keydown', event => {
    if (event.key === 'Escape') { input.value = ''; query(); }
  });
  search.addEventListener('submit', event => { event.preventDefault(); results.querySelector('a')?.click(); });

  document.addEventListener('click', event => {
    const link = event.target.closest('a[href^="#"]');
    if (!link) return;
    const target = document.getElementById(link.hash.slice(1));
    if (!target) return;
    if (mobile.matches) contents.open = false;
    // Keep deep-link navigation and keyboard focus together without stealing focus on scroll.
    target.setAttribute('tabindex', '-1');
    target.focus({preventScroll: true});
  });
  let scheduled = false;
  const updatePosition = () => {
    scheduled = false;
    let active = sections[0]?.id;
    for (const section of sections) {
      if (section.getBoundingClientRect().top <= 155) active = section.id;
    }
    links.forEach(link => {
      if (link.hash === `#${active}`) link.setAttribute('aria-current', 'location');
      else link.removeAttribute('aria-current');
    });
    const available = document.documentElement.scrollHeight - innerHeight;
    document.querySelector('#reading-progress').style.width = `${available > 0 ? Math.min(100, Math.max(0, scrollY / available * 100)) : 100}%`;
  };
  const schedulePosition = () => { if (!scheduled) { scheduled = true; requestAnimationFrame(updatePosition); } };
  addEventListener('scroll', schedulePosition, {passive: true});
  addEventListener('resize', schedulePosition);
  addEventListener('load', schedulePosition);
  updatePosition();
})();
