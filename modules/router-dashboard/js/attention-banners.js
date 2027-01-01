/**
 * Attention banners: conditions from /api/attention that need the operator
 * (reboot needed, a disk filling, HA alerts, certificates expiring), shown
 * above every page until fixed or dismissed.
 * docs/router-dashboard.md#attention-banners
 */
class AttentionBanners {
  constructor(config = {}) {
    this.selector = config.selector || '#attention-banners';
    this.refreshInterval = config.refreshInterval || 60000;
    this.storageKey = 'router-dashboard-dismissed-banners';
    // WHY: a dismissal is a snooze; a condition still there a day later
    // comes back.
    this.dismissForMs = 24 * 60 * 60 * 1000;
    this.element = null;
    this.banners = [];
    this.renderedSignature = null;
  }

  escapeHtml(value) {
    return String(value ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  start() {
    this.element = document.querySelector(this.selector);
    if (!this.element) return;
    this.element.addEventListener('click', event => {
      const button = event.target.closest('[data-dismiss-key]');
      if (!button) return;
      this.dismiss(button.dataset.dismissKey);
    });
    this.tick();
    setInterval(() => this.tick(), this.refreshInterval);
  }

  loadDismissed() {
    try {
      const stored = JSON.parse(localStorage.getItem(this.storageKey) || '{}');
      return stored && typeof stored === 'object' ? stored : {};
    } catch {
      return {};
    }
  }

  saveDismissed(dismissed) {
    try {
      localStorage.setItem(this.storageKey, JSON.stringify(dismissed));
    } catch {
      // Ignore storage failures in locked-down browsers.
    }
  }

  // INVARIANT: the key names the condition (the generation, the
  // certificate's expiry), so a new condition is not hidden by an old dismissal.
  dismiss(key) {
    const dismissed = this.loadDismissed();
    dismissed[key] = Date.now();
    this.saveDismissed(dismissed);
    this.render();
  }

  visibleBanners() {
    const now = Date.now();
    const dismissed = this.loadDismissed();
    const live = new Set(this.banners.map(banner => banner.key));
    let changed = false;
    for (const [key, at] of Object.entries(dismissed)) {
      if (!live.has(key) || now - at > this.dismissForMs) {
        delete dismissed[key];
        changed = true;
      }
    }
    if (changed) this.saveDismissed(dismissed);
    return this.banners.filter(banner => !(banner.key in dismissed));
  }

  async tick() {
    try {
      const data = await window.pollJSON('/api/attention');
      this.banners = Array.isArray(data.banners) ? data.banners : [];
    } catch {
      // The poll-health footer reports the failing endpoint; keep the last banners.
    }
    this.render();
  }

  render() {
    if (!this.element) return;
    const banners = this.visibleBanners();
    // WHY: an unchanged set is not rebuilt, so a focused Dismiss button
    // keeps its focus across polls.
    const signature = JSON.stringify(banners);
    if (signature === this.renderedSignature) return;
    this.renderedSignature = signature;
    this.element.hidden = banners.length === 0;
    this.element.innerHTML = banners.map(banner => `
      <div class="attention-banner" data-severity="${this.escapeHtml(banner.severity)}" data-banner-id="${this.escapeHtml(banner.id)}" role="${banner.severity === 'critical' ? 'alert' : 'status'}">
        <div class="attention-text">
          <strong>${this.escapeHtml(banner.title)}</strong>
          <span>${this.escapeHtml(banner.detail)}</span>
        </div>
        <button class="attention-dismiss" type="button" data-dismiss-key="${this.escapeHtml(banner.key)}" aria-label="Dismiss: ${this.escapeHtml(banner.title)}">Dismiss</button>
      </div>`).join('');
  }
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { AttentionBanners };
} else {
  window.AttentionBanners = AttentionBanners;
}
