// Unit tests for js/poll-health.js and js/attention-banners.js: node --test test_attention.js
const assert = require('node:assert/strict');
const test = require('node:test');
const { PollHealth, PollHealthFooter } = require('../js/poll-health.js');
const { AttentionBanners } = require('../js/attention-banners.js');

const reply = (ok, status = 200) => Promise.resolve({ ok, status });

test('a healthy poll is no problem; a failing one names the endpoint', async () => {
  let next = reply(true);
  const health = new PollHealth(() => next);
  await health.fetch('/api/system/status');
  assert.deepEqual(health.problems(), []);
  next = reply(false, 502);
  await health.fetch('/api/gateway/health?x=1');
  assert.deepEqual(health.problems().map(p => [p.endpoint, p.state, p.detail]), [['/api/gateway/health', 'failing', 'HTTP 502']]);
  next = reply(true);
  await health.fetch('/api/gateway/health');
  assert.deepEqual(health.problems(), []);
});

test('a network error is failing and still rejects', async () => {
  const health = new PollHealth(() => Promise.reject(new Error('Failed to fetch')));
  await assert.rejects(health.fetch('/api/dns/stats'));
  assert.equal(health.problems()[0].detail, 'Failed to fetch');
});

test('a request open past the limit is stale', () => {
  const health = new PollHealth(() => new Promise(() => {}));
  health.fetch('/api/clients');
  const now = Date.now();
  assert.deepEqual(health.problems(now + 1000), []);
  assert.equal(health.problems(now + 31000)[0].state, 'stale');
});

test('an endpoint no longer polled is forgotten', async () => {
  const health = new PollHealth(() => reply(false, 500));
  await health.fetch('/api/speedtest/status');
  assert.equal(health.problems().length, 1);
  assert.deepEqual(health.problems(Date.now() + 6 * 60 * 1000), []);
  assert.equal(health.tracked(), 0);
});

test('the footer turns amber and names the endpoint', async () => {
  const health = new PollHealth(() => reply(false, 500));
  const footer = new PollHealthFooter(health);
  footer.element = { dataset: {}, textContent: '', title: '' };
  footer.render();
  assert.equal(footer.element.dataset.state, 'unknown');
  await health.fetch('/api/dns/stats');
  footer.render();
  assert.equal(footer.element.dataset.state, 'amber');
  assert.equal(footer.element.textContent, '/dns/stats failing');
  health.fetchImpl = () => reply(true);
  await health.fetch('/api/dns/stats');
  footer.render();
  assert.equal(footer.element.dataset.state, 'green');
  assert.equal(footer.element.textContent, 'All polls healthy');
});

function withStorage(fn) {
  const store = new Map();
  globalThis.localStorage = {
    getItem: key => (store.has(key) ? store.get(key) : null),
    setItem: (key, value) => store.set(key, String(value)),
  };
  try { fn(store); } finally { delete globalThis.localStorage; }
}

test('a dismissed banner stays hidden until its condition changes', () => withStorage(() => {
  const banners = new AttentionBanners();
  banners.banners = [{ id: 'reboot-needed', key: 'reboot-needed:/nix/store/a', severity: 'warning', title: 'Reboot needed', detail: '' }];
  banners.dismiss('reboot-needed:/nix/store/a');
  assert.deepEqual(banners.visibleBanners(), []);
  banners.banners = [{ id: 'reboot-needed', key: 'reboot-needed:/nix/store/b', severity: 'warning', title: 'Reboot needed', detail: '' }];
  assert.equal(banners.visibleBanners().length, 1);
  // The old dismissal was for a condition that is gone, so it was dropped.
  assert.deepEqual(Object.keys(banners.loadDismissed()), []);
}));

test('a dismissal expires after a day', () => withStorage(store => {
  const banners = new AttentionBanners();
  banners.banners = [{ id: 'disk:/', key: 'disk:/', severity: 'critical', title: 'Disk', detail: '' }];
  store.set(banners.storageKey, JSON.stringify({ 'disk:/': Date.now() - 25 * 60 * 60 * 1000 }));
  assert.equal(banners.visibleBanners().length, 1);
}));

test('banner text is escaped', () => withStorage(() => {
  const banners = new AttentionBanners();
  banners.element = { hidden: true, innerHTML: '' };
  banners.banners = [{ id: 'cert:/x', key: 'k', severity: 'warning', title: '<b>x</b>', detail: '"y"' }];
  banners.render();
  assert.equal(banners.element.hidden, false);
  assert.ok(banners.element.innerHTML.includes('&lt;b&gt;x&lt;/b&gt;'));
  assert.ok(!banners.element.innerHTML.includes('<b>'));
}));
