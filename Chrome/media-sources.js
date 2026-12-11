// Executed in an isolated world by the macOS browser and the Chrome popup.
(() => {
  const playerSources = new Set();
  const otherSources = new Set();
  const covers = Object.create(null);
  function artwork(raw, base) {
    if (!raw) return null;
    try {
      const url = new URL(raw, base);
      return ["http:", "https:"].includes(url.protocol) && !url.username && !url.password
        && url.href.length <= 8192 ? url.href : null;
    } catch { return null; }
  }
  const meta = ['meta[property="og:image:secure_url"]', 'meta[property="og:image"]', 'meta[name="twitter:image"]']
    .map(selector => artwork(document.querySelector(selector)?.content, document.baseURI)).find(Boolean);
  const mainPlayers = document.querySelectorAll("video");
  const poster = (mainPlayers.length === 1 && artwork(mainPlayers[0].getAttribute("poster"), document.baseURI)) || meta || null;
  function add(target, raw, base, cover) {
    if (!raw || target.size >= 24) return;
    let url;
    try { url = new URL(raw, base); } catch { return; }
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password) return;
    if (!/\.(m3u8|mp4)$/i.test(url.pathname)) return;
    url.hash = "";
    target.add(url.href);
    if (cover) covers[url.href] = cover;
  }

  function inspect(doc, topLevel) {
    const players = Array.from(doc.querySelectorAll("video"));
    for (const player of players) {
      // In pages with several players we cannot assign the page title to one by guessing.
      const group = topLevel && players.length === 1 ? playerSources : otherSources;
      const cover = artwork(player.getAttribute("poster"), doc.baseURI) || (topLevel && players.length === 1 ? meta : null);
      add(group, player.currentSrc, doc.baseURI, cover);
      add(group, player.getAttribute("src"), doc.baseURI, cover);
      for (const source of player.querySelectorAll("source[src]")) add(group, source.src, doc.baseURI, cover);
    }
    for (const entry of doc.defaultView?.performance.getEntriesByType("resource") || []) {
      if (/\.m3u8(?:[?#]|$)/i.test(entry.name)) add(otherSources, entry.name, doc.baseURI);
    }
    for (const frame of doc.querySelectorAll("iframe")) {
      if (frame.contentDocument) inspect(frame.contentDocument, false);
    }
  }

  add(playerSources, location.href, document.baseURI);
  inspect(document, true);
  const candidates = Array.from(playerSources);
  const unconfirmed = Array.from(otherSources).filter(url => !playerSources.has(url));
  return {title: document.title, candidates, unconfirmed, poster, covers};
})()
