/**
 * Health summary strip
 * One band above the Overview grid: overall state and headline figures,
 * each linking to the page (and widget) holding the detail.
 */
class HealthStrip {
  constructor(config = {}) {
    this.selector = config.selector || '#health-strip';
    this.refreshInterval = config.refreshInterval || 30000;
    this.navigate = config.navigate || (() => {});
    this.alertsUrl = config.alertsUrl || null;
    this.element = null;
    this.intervalId = null;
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
      const item = event.target.closest('[data-target-page]');
      if (!item) return;
      this.navigate(item.dataset.targetPage, item.dataset.targetWidget || null);
    });
    this.tick();
    this.intervalId = setInterval(() => this.tick(), this.refreshInterval);
  }

  stop() {
    if (this.intervalId) clearInterval(this.intervalId);
    this.intervalId = null;
  }

  async tick() {
    try {
      const response = await window.pollFetch('/api/health/summary');
      if (!response.ok) throw new Error(`API error: ${response.status}`);
      this.render(await response.json());
    } catch (error) {
      this.renderError(error.message);
    }
  }

  renderError(message) {
    if (!this.element) return;
    this.element.dataset.state = 'unknown';
    this.element.innerHTML = `
      <div class="health-item health-item-state">
        <span class="health-dot"></span>
        <div>
          <div class="health-label">Health</div>
          <div class="health-value">Summary unavailable</div>
          <div class="health-sub">${this.escapeHtml(message)}</div>
        </div>
      </div>`;
  }

  sparkline(points) {
    if (!Array.isArray(points) || points.length < 2) return '';
    const values = points.map(point => Number(point[1]) || 0);
    const min = Math.min(...values);
    const max = Math.max(...values);
    const span = max - min || 1;
    const coords = values.map((value, index) => {
      const x = (index / (values.length - 1)) * 100;
      const y = 22 - ((value - min) / span) * 20;
      return `${x.toFixed(1)},${y.toFixed(1)}`;
    }).join(' ');
    return `<svg class="health-sparkline" viewBox="0 0 100 24" preserveAspectRatio="none" aria-hidden="true">
      <polyline points="${coords}" fill="none" stroke="currentColor" stroke-width="1.5" vector-effect="non-scaling-stroke"/>
    </svg>`;
  }

  item({ label, value, sub = '', state = '', page = null, widget = null, href = null, title = '', extra = '' }) {
    const attrs = [
      `class="health-item${state ? ` health-${state}` : ''}"`,
      title ? `title="${this.escapeHtml(title)}"` : ''
    ];
    const body = `
      <div class="health-label">${this.escapeHtml(label)}</div>
      <div class="health-value">${this.escapeHtml(value)}</div>
      ${sub ? `<div class="health-sub">${this.escapeHtml(sub)}</div>` : ''}
      ${extra}`;
    if (href) {
      return `<a ${attrs.join(' ')} href="${this.escapeHtml(href)}">${body}</a>`;
    }
    if (page) {
      attrs.push(`data-target-page="${this.escapeHtml(page)}"`);
      if (widget) attrs.push(`data-target-widget="${this.escapeHtml(widget)}"`);
      return `<button type="button" ${attrs.join(' ')}>${body}</button>`;
    }
    return `<div ${attrs.join(' ')}>${body}</div>`;
  }

  render(data) {
    if (!this.element) return;
    const state = data.state || 'unknown';
    const wan = data.wan || {};
    const services = data.services || {};
    const clients = data.clients || {};
    const prometheus = data.prometheus || {};
    const reasons = data.reasons || [];
    this.element.dataset.state = state;

    const gatewayProblem = reasons.some(reason => /^(Gateway|WAN|\d+ of \d+ upstream)/.test(reason));
    const stateItem = `
      <button type="button" class="health-item health-item-state" data-target-page="${gatewayProblem ? 'overview' : 'services'}"
        ${gatewayProblem ? 'data-target-widget="gateway"' : ''}
        title="${this.escapeHtml(reasons.join('\n') || 'No problems found')}">
        <span class="health-dot" aria-hidden="true"></span>
        <div>
          <div class="health-label">State</div>
          <div class="health-value">${this.escapeHtml(data.headline || state)}</div>
          ${reasons.length > 1 ? `<div class="health-sub">+${reasons.length - 1} more</div>` : ''}
        </div>
      </button>`;

    const wanValue = {
      up: 'Reachable',
      degraded: `${wan.up}/${wan.total} targets`,
      down: 'Unreachable',
      unknown: 'No probes'
    }[wan.state] || '--';
    const wanSub = wan.latency != null
      ? `${Number(wan.latency).toFixed(1)} ms` + (wan.gateway?.latency != null ? ` · gw ${Number(wan.gateway.latency).toFixed(1)} ms` : '')
      : (wan.gateway ? `gateway ${wan.gateway.status}` : '');

    const failedCount = services.problemCount || 0;

    const alertsSub = prometheus.available
      ? (prometheus.alertsFiring ? `${prometheus.alertsFiring} firing now` : 'none firing')
      : 'Prometheus unavailable';

    let availabilityValue = '--';
    let availabilitySub = prometheus.available ? '' : 'Prometheus unavailable';
    if (prometheus.available && prometheus.availability30d != null) {
      availabilityValue = `${prometheus.availability30d}%`;
      const window = prometheus.availabilityWindowDays >= 30 ? '30d' : `${prometheus.availabilityWindowDays}d`;
      const reboots = prometheus.reboots30d || 0;
      availabilitySub = `${window} · ${reboots} reboot${reboots === 1 ? '' : 's'}`;
    }

    this.element.innerHTML = [
      stateItem,
      this.item({
        label: 'WAN',
        value: wanValue,
        sub: wanSub,
        state: { up: 'green', degraded: 'amber', down: 'red' }[wan.state] || '',
        page: 'overview',
        widget: 'gateway'
      }),
      this.item({
        label: 'Active clients',
        value: clients.active ?? '--',
        sub: `${clients.online ?? 0} confirmed · ${clients.known ?? 0} known`,
        page: 'clients',
        title: 'Clients with a live neighbour entry. Trend: ARP entries over 24h.',
        extra: this.sparkline(clients.trend)
      }),
      this.item({
        label: 'Services',
        value: failedCount ? `${failedCount} failed` : 'All running',
        sub: `${services.monitored ?? 0} monitored`,
        state: failedCount ? 'amber' : 'green',
        page: 'services',
        title: [ ...(services.inactive || []).map(entry => `${entry.name}: ${entry.status}`), ...(services.failedUnits || []) ].join('\n')
      }),
      this.item({
        label: 'Alerts 24h',
        value: prometheus.available ? String(prometheus.alerts24h ?? 0) : '--',
        sub: alertsSub,
        state: prometheus.alertsFiring ? 'amber' : '',
        href: this.alertsUrl
      }),
      this.item({
        label: 'Availability',
        value: availabilityValue,
        sub: availabilitySub,
        page: 'overview',
        widget: 'system-info',
        title: 'Share of 5-minute steps in which the router\'s own Prometheus scraped node metrics.'
      })
    ].join('');
  }
}

window.HealthStrip = HealthStrip;
