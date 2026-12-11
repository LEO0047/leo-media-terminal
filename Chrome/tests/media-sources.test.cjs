const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');
const script = fs.readFileSync(path.join(__dirname, '../media-sources.js'), 'utf8');

function scan(clips) {
  const url = 'https://example.invalid/videos/one';
  const videos = clips.map(([src, poster]) => ({
    currentSrc: src, getAttribute: key => key === 'poster' ? poster : src, querySelectorAll: () => [],
  }));
  const document = {
    title: 'Example', baseURI: url,
    querySelectorAll: tag => tag === 'video' ? videos : [],
    querySelector: tag => tag === 'meta[property="og:image"]' ? {content: '/page.jpg'} : null,
    defaultView: {performance: {getEntriesByType: () => []}},
  };
  return vm.runInNewContext(script, {document, location: new URL(url), URL});
}

test('Chrome and WebKit associate a poster with the selected media', () => {
  const source = 'https://example.invalid/a.mp4';
  assert.equal(scan([[source, 'still.jpg']]).covers[source], 'https://example.invalid/videos/still.jpg');
  assert.equal(scan([[source, null]]).covers[source], 'https://example.invalid/page.jpg');
  const second = 'https://example.invalid/b.m3u8';
  const result = scan([[source, '/a.jpg'], [second, 'file:///tmp/secret']]);
  assert.equal(result.covers[source], 'https://example.invalid/a.jpg');
  assert.equal(result.covers[second], undefined);
});
