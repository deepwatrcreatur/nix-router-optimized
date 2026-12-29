/**
 * Activity Widget
 * Newest-first feed of typed router events from /api/events (a fixed
 * allowlist of journal sources on the server), with E/W/I severity toggles.
 */
class ActivityWidget extends BaseWidget {
  constructor(config = {}) {
    super(config);
    this.title = config.title || 'Activity';
    this.hours = config.hours || 24;
    this.severityLabels = { E: 'Errors', W: 'Warnings', I: 'Info' };
    this.enabled = this.loadEnabled();
    this.events = [];
  }

  get storageKey() {
    return `router-dashboard-activity-severities:${this.id}`;
  }

  loadEnabled() {
    try {
      const saved = JSON.parse(localStorage.getItem(this.storageKey) || 'null');
      if (Array.isArray(saved)) return new Set(saved.filter(s => s in this.severityLabels));
    } catch {
      // Fall through to the default.
    }
    return new Set(Object.keys(this.severityLabels));
  }

  saveEnabled() {
    try {
      localStorage.setItem(this.storageKey, JSON.stringify([...this.enabled]));
    } catch {
      // Storage may be unavailable; the choice lasts for this page view.
    }
  }

  escapeHtml(value) {
    return String(value ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  getMarkup() {
    const toggles = Object.entries(this.severityLabels).map(([severity, label]) => `
      <button type="button" class="activity-toggle activity-sev-${severity}${this.enabled.has(severity) ? ' is-active' : ''}"
        data-severity="${severity}" aria-pressed="${this.enabled.has(severity)}" title="${label}">
        ${severity} <span class="activity-count" id="${this.id}-count-${severity}">0</span>
      </button>`).join('');
    return `
      <div class="widget-header">
        <h2>${this.title}</h2>
        <div class="activity-toggles" role="group" aria-label="Severity">${toggles}</div>
      </div>
      <div class="widget-body no-padding">
        <ol class="activity-list" id="${this.id}-list">
          <li class="activity-empty">Loading…</li>
        </ol>
      </div>
    `;
  }

  onMounted() {
    this.container.querySelectorAll('.activity-toggle').forEach(button => {
      button.addEventListener('click', () => {
        const severity = button.dataset.severity;
        if (this.enabled.has(severity)) {
          this.enabled.delete(severity);
        } else {
          this.enabled.add(severity);
        }
        button.classList.toggle('is-active', this.enabled.has(severity));
        button.setAttribute('aria-pressed', String(this.enabled.has(severity)));
        this.saveEnabled();
        this.renderList();
      });
    });
  }

  async onTick() {
    const list = document.getElementById(`${this.id}-list`);
    try {
      const data = await this.fetchAPI(`/events?hours=${this.hours}&limit=200`);
      this.hideLoading();
      if (!data.available) {
        this.events = [];
        if (list) list.innerHTML = `<li class="activity-empty">${this.escapeHtml(data.message || 'Activity unavailable')}</li>`;
        return;
      }
      this.events = data.events || [];
      Object.keys(this.severityLabels).forEach(severity => {
        this.updateElement(`#${this.id}-count-${severity}`, String((data.counts || {})[severity] || 0));
      });
      this.renderList();
    } catch (error) {
      if (list) list.innerHTML = `<li class="activity-empty">${this.escapeHtml(error.message)}</li>`;
    }
  }

  formatTime(ts) {
    const date = new Date(ts * 1000);
    const sameDay = date.toDateString() === new Date().toDateString();
    return sameDay
      ? date.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' })
      : date.toLocaleString([], { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' });
  }

  renderList() {
    const list = document.getElementById(`${this.id}-list`);
    if (!list) return;
    const shown = this.events.filter(event => this.enabled.has(event.severity));
    if (!shown.length) {
      list.innerHTML = `<li class="activity-empty">${this.events.length ? 'No events at the selected severities' : `No events in the last ${this.hours}h`}</li>`;
      return;
    }
    list.innerHTML = shown.map(event => `
      <li class="activity-item activity-sev-${this.escapeHtml(event.severity)}">
        <span class="activity-badge">${this.escapeHtml(event.severity)}</span>
        <div class="activity-text">
          <div class="activity-title">${this.escapeHtml(event.title)}</div>
          ${event.detail ? `<div class="activity-detail">${this.escapeHtml(event.detail)}</div>` : ''}
        </div>
        <time class="activity-time" datetime="${new Date(event.ts * 1000).toISOString()}"
          title="${this.escapeHtml(event.source)}">${this.escapeHtml(this.formatTime(event.ts))}</time>
      </li>`).join('');
  }
}

window.ActivityWidget = ActivityWidget;
