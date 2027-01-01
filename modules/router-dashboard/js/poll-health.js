/**
 * Poll health: every API poll records its result here, so the sidebar footer
 * can tell a dead widget from a quiet network.
 * docs/router-dashboard.md#poll-health-footer
 */
class PollHealth {
  constructor(fetchImpl = (url, options) => globalThis.fetch(url, options)) {
    this.fetchImpl = fetchImpl;
    this.endpoints = new Map();
    // A request still open after this long is stale (a hung backend).
    this.staleAfterMs = 30000;
    // An endpoint nothing has asked for in this long is no longer polled.
    this.forgetAfterMs = 5 * 60 * 1000;
  }

  // WHY: the query string is per request (limits, search terms); the
  // endpoint is what the operator can act on.
  endpointOf(url) {
    return String(url).split('?')[0];
  }

  async fetch(url, options) {
    const endpoint = this.endpointOf(url);
    const entry = this.endpoints.get(endpoint) || { endpoint, pending: 0, ok: null, error: '' };
    entry.pending += 1;
    entry.lastAttempt = Date.now();
    entry.pendingSince = entry.pendingSince || entry.lastAttempt;
    this.endpoints.set(endpoint, entry);
    try {
      const response = await this.fetchImpl(url, options);
      this.settle(entry, response.ok, response.ok ? '' : `HTTP ${response.status}`);
      return response;
    } catch (error) {
      this.settle(entry, false, error.message || 'request failed');
      throw error;
    }
  }

  settle(entry, ok, error) {
    entry.pending = Math.max(0, entry.pending - 1);
    if (entry.pending === 0) entry.pendingSince = null;
    entry.ok = ok;
    entry.error = error;
    if (ok) entry.lastOk = Date.now();
  }

  /** Endpoints that failed last time or have a request open too long. */
  problems(now = Date.now()) {
    const problems = [];
    for (const [endpoint, entry] of this.endpoints) {
      if (now - entry.lastAttempt > this.forgetAfterMs && !entry.pending) {
        this.endpoints.delete(endpoint);
        continue;
      }
      if (entry.pending && now - entry.pendingSince > this.staleAfterMs) {
        problems.push({ endpoint, state: 'stale', detail: `no answer for ${Math.round((now - entry.pendingSince) / 1000)}s` });
      } else if (entry.ok === false) {
        problems.push({ endpoint, state: 'failing', detail: entry.error });
      }
    }
    return problems.sort((a, b) => a.endpoint.localeCompare(b.endpoint));
  }

  tracked() {
    return this.endpoints.size;
  }
}

class PollHealthFooter {
  constructor(health, config = {}) {
    this.health = health;
    this.selector = config.selector || '#poll-health';
    this.refreshInterval = config.refreshInterval || 5000;
    this.element = null;
  }

  start() {
    this.element = document.querySelector(this.selector);
    if (!this.element) return;
    this.render();
    setInterval(() => this.render(), this.refreshInterval);
  }

  render() {
    const problems = this.health.problems();
    const el = this.element;
    if (this.health.tracked() === 0) {
      el.dataset.state = 'unknown';
      el.textContent = 'Waiting for the first polls';
      el.title = '';
      return;
    }
    if (problems.length === 0) {
      el.dataset.state = 'green';
      el.textContent = 'All polls healthy';
      el.title = `${this.health.tracked()} endpoints answering`;
      return;
    }
    el.dataset.state = 'amber';
    const names = problems.map(p => p.endpoint.replace(/^\/api/, ''));
    el.textContent = problems.length === 1
      ? `${names[0]} ${problems[0].state}`
      : `${problems.length} endpoints failing or stale`;
    el.title = problems.map(p => `${p.endpoint}: ${p.state} (${p.detail})`).join('\n');
  }
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { PollHealth, PollHealthFooter };
} else {
  window.PollHealth = PollHealth;
  window.PollHealthFooter = PollHealthFooter;
  window.pollHealth = new PollHealth();
  window.pollFetch = (url, options) => window.pollHealth.fetch(url, options);
}
