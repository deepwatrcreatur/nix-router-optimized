/**
 * Top Talkers Widget
 * LAN hosts ranked by bytes over the last 24 hours, from /api/top-talkers
 * (per-MAC nftables counters folded into hourly totals on the server).
 */
class TopTalkersWidget extends BaseWidget {
  constructor(config = {}) {
    super(config);
    this.title = config.title || 'Top talkers';
    this.hours = config.hours || 24;
    this.limit = config.limit || 10;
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
    return `
      <div class="widget-header">
        <h2>${this.title}</h2>
        <span class="top-talkers-window" id="${this.id}-window">${this.hours}h</span>
      </div>
      <div class="widget-body no-padding">
        <ol class="top-talkers-list" id="${this.id}-list">
          <li class="top-talkers-empty">Loading…</li>
        </ol>
        <div class="top-talkers-footer" id="${this.id}-footer" hidden></div>
      </div>
    `;
  }

  async onTick() {
    const list = document.getElementById(`${this.id}-list`);
    try {
      const data = await this.fetchAPI(`/top-talkers?hours=${this.hours}&limit=${this.limit}`);
      this.hideLoading();
      this.renderTalkers(data);
    } catch (error) {
      this.hideLoading();
      if (list) list.innerHTML = `<li class="top-talkers-empty">${this.escapeHtml(error.message)}</li>`;
      this.setFooter('');
    }
  }

  setFooter(html) {
    const footer = document.getElementById(`${this.id}-footer`);
    if (!footer) return;
    footer.innerHTML = html;
    footer.hidden = !html;
  }

  coverageText(data) {
    // The window is partly empty until the dashboard has sampled for its length.
    const since = data.since;
    if (!since || since <= data.generatedAt - this.hours * 3600) return `${this.hours}h`;
    const date = new Date(since * 1000);
    return `since ${date.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}`;
  }

  renderTalkers(data) {
    const list = document.getElementById(`${this.id}-list`);
    if (!list) return;
    if (!data.available) {
      list.innerHTML = `<li class="top-talkers-empty">${this.escapeHtml(data.message || 'Top talkers unavailable')}</li>`;
      this.setFooter('');
      return;
    }
    this.updateElement(`#${this.id}-window`, this.coverageText(data));
    const hosts = data.hosts || [];
    if (!hosts.length) {
      list.innerHTML = '<li class="top-talkers-empty">No LAN traffic counted yet</li>';
    } else {
      const top = hosts[0].total || 1;
      list.innerHTML = hosts.map((host, index) => {
        const name = host.name || host.ipv4 || host.mac;
        // Whatever names the host is left out of the line under it.
        const sub = [host.name ? host.ipv4 : null, host.name || host.ipv4 ? host.mac : null, host.network]
          .filter(Boolean).join(' · ');
        const upPct = (host.up / top) * 100;
        const downPct = (host.down / top) * 100;
        return `
          <li class="top-talkers-item" data-mac="${this.escapeHtml(host.mac)}">
            <span class="top-talkers-rank">${index + 1}</span>
            <div class="top-talkers-host">
              <div class="top-talkers-name" title="${this.escapeHtml(host.vendor || '')}">${this.escapeHtml(name)}</div>
              ${sub ? `<div class="top-talkers-sub">${this.escapeHtml(sub)}</div>` : ''}
            </div>
            <div class="top-talkers-bytes">
              <div class="top-talkers-total">${this.formatBytes(host.total)}</div>
              <div class="top-talkers-split">
                <span class="top-talkers-down" title="Download">↓ ${this.formatBytes(host.down)}</span>
                <span class="top-talkers-up" title="Upload">↑ ${this.formatBytes(host.up)}</span>
              </div>
            </div>
            <div class="top-talkers-bar" aria-hidden="true">
              <span class="top-talkers-bar-down" style="width:${downPct.toFixed(2)}%"></span>
              <span class="top-talkers-bar-up" style="width:${upPct.toFixed(2)}%"></span>
            </div>
          </li>`;
      }).join('');
    }
    const notes = [];
    const more = (data.hostCount || 0) - hosts.length;
    if (more > 0) notes.push(`${more} more host${more === 1 ? '' : 's'}`);
    const unattributed = (data.unattributed?.up || 0) + (data.unattributed?.down || 0);
    if (unattributed > 0) {
      notes.push(`<span title="Traffic of hosts beyond topTalkers.maxHosts">${this.formatBytes(unattributed)} unattributed</span>`);
    }
    this.setFooter(notes.join(' · '));
  }
}

window.TopTalkersWidget = TopTalkersWidget;
