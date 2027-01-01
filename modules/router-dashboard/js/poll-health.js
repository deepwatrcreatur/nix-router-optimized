/**
 * Poll health: every API poll (window.pollJSON) records its result here, so the sidebar footer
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

  /**
   * Fetch and parse a JSON poll. The poll counts as answered only once its
   * body has been parsed, so a truncated or stalled body is failing or stale.
   */
  async fetchJSON(url, options) {
    const endpoint = this.endpointOf(url);
    const entry = this.endpoints.get(endpoint) || { endpoint, open: new Map(), nextId: 0, ok: null, error: '' };
    const id = entry.nextId++;
    const startedAt = Date.now();
    entry.open.set(id, startedAt);
    entry.lastAttempt = startedAt;
    this.endpoints.set(endpoint, entry);
    try {
      const response = await this.fetchImpl(url, options);
      if (!response.ok) {
        throw new Error(`HTTP ${response.status}`);
      }
      const data = await response.json();
      this.settle(entry, id, true, '');
      return data;
    } catch (error) {
      this.settle(entry, id, false, error.message || 'request failed');
      throw error;
    }
  }

  settle(entry, id, ok, error) {
    entry.open.delete(id);
    entry.ok = ok;
    entry.error = error;
    if (ok) entry.lastOk = Date.now();
  }

  // WHY: widgets share endpoints (/api/interfaces/stats), so polls overlap;
  // only the oldest request still open says whether the backend hangs.
  oldestOpen(entry) {
    let oldest = null;
    for (const startedAt of entry.open.values()) {
      if (oldest === null || startedAt < oldest) oldest = startedAt;
    }
    return oldest;
  }

  /** Endpoints that failed last time or have a request open too long. */
  problems(now = Date.now()) {
    const problems = [];
    for (const [endpoint, entry] of this.endpoints) {
      const oldest = this.oldestOpen(entry);
      if (oldest === null && now - entry.lastAttempt > this.forgetAfterMs) {
        this.endpoints.delete(endpoint);
        continue;
      }
      if (oldest !== null && now - oldest > this.staleAfterMs) {
        problems.push({ endpoint, state: 'stale', detail: `no answer for ${Math.round((now - oldest) / 1000)}s` });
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
  window.pollJSON = (url, options) => window.pollHealth.fetchJSON(url, options);
}
