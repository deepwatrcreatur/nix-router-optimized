/**
 * Clients Widget
 * One table of every device the router knows: DHCP leases, ARP/NDP
 * neighbours and declared reservations, joined by MAC address.
 */
class ClientsWidget extends BaseWidget {
  constructor(config = {}) {
    super(config);
    this.title = 'Clients';
    this.widgetClass = 'widget-full clients-widget';
    this.clients = [];
    this.filters = { text: '', presence: 'present', network: '', showHidden: false };
    this.sort = { key: 'presence', direction: 1 };
    this.columns = [
      { key: 'name', label: 'Name' },
      { key: 'mac', label: 'MAC / vendor' },
      { key: 'ipv4', label: 'IPv4' },
      { key: 'ipv6', label: 'IPv6' },
      { key: 'network', label: 'Network' },
      { key: 'lease', label: 'Lease' },
      { key: 'presence', label: 'Status' },
      { key: 'lastSeen', label: 'Last seen' }
    ];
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
        <h2>Clients</h2>
        <span class="status-badge" id="${this.id}-status">--</span>
      </div>
      <div class="widget-body clients-body">
        <div class="clients-controls">
          <input type="search" class="clients-search" id="${this.id}-search"
            placeholder="host, MAC, IP or vendor" aria-label="Filter clients">
          <select id="${this.id}-presence" aria-label="Presence">
            <option value="present">Present</option>
            <option value="online">Confirmed online</option>
            <option value="all">All known</option>
          </select>
          <select id="${this.id}-network" aria-label="Network">
            <option value="">All networks</option>
          </select>
          <label class="clients-toggle">
            <input type="checkbox" id="${this.id}-hidden"> router &amp; infrastructure
          </label>
          <span class="clients-count" id="${this.id}-count"></span>
        </div>
        <div class="clients-table-wrap">
          <table class="data-table clients-table">
            <thead><tr>${this.columns.map(column =>
              `<th scope="col"><button type="button" class="clients-sort" data-sort="${column.key}">${column.label}<span class="clients-sort-mark"></span></button></th>`
            ).join('')}</tr></thead>
            <tbody id="${this.id}-rows">
              <tr><td colspan="${this.columns.length}" class="clients-empty">Loading...</td></tr>
            </tbody>
          </table>
        </div>
      </div>
    `;
  }

  onMounted() {
    const byId = suffix => this.container.querySelector(`#${this.id}-${suffix}`);
    byId('search').addEventListener('input', event => {
      this.filters.text = event.target.value.trim().toLowerCase();
      this.renderRows();
    });
    byId('presence').addEventListener('change', event => {
      this.filters.presence = event.target.value;
      this.renderRows();
    });
    byId('network').addEventListener('change', event => {
      this.filters.network = event.target.value;
      this.renderRows();
    });
    byId('hidden').addEventListener('change', event => {
      this.filters.showHidden = event.target.checked;
      this.renderRows();
    });
    this.container.querySelector('thead').addEventListener('click', event => {
      const button = event.target.closest('[data-sort]');
      if (!button) return;
      const key = button.dataset.sort;
      this.sort = { key, direction: this.sort.key === key ? -this.sort.direction : 1 };
      this.renderRows();
    });
  }

  async onTick() {
    try {
      const data = await this.fetchAPI('/clients');
      this.clients = data.clients || [];
      this.updateNetworks(data.networks || []);
      const summary = data.summary || {};
      const status = this.container.querySelector(`#${this.id}-status`);
      if (status) {
        status.className = 'status-badge status-up';
        status.textContent = `${(summary.online || 0) + (summary.idle || 0)} PRESENT`;
      }
      this.renderRows();
    } catch (error) {
      this.updateHTML(`#${this.id}-rows`,
        `<tr><td colspan="${this.columns.length}" class="clients-empty">${this.escapeHtml(error.message)}</td></tr>`);
    }
  }

  /** Global search: show one client by MAC, whatever the current filters hide. */
  focusSearchResult(target) {
    const { mac, hidden = false } = typeof target === 'object' && target !== null ? target : { mac: target };
    const byId = suffix => this.container.querySelector(`#${this.id}-${suffix}`);
    const client = (this.clients || []).find(entry => entry.mac === mac);
    // Search fetches /clients itself, so it can know a hidden client this
    // table has not loaded yet; trust its flag as well as our own data.
    const showHidden = Boolean(hidden || (client && client.hidden) || this.filters.showHidden);
    this.filters = { text: mac.toLowerCase(), presence: 'all', network: '', showHidden };
    byId('search').value = mac;
    byId('presence').value = 'all';
    byId('network').value = '';
    byId('hidden').checked = this.filters.showHidden;
    this.renderRows();
    const row = this.container.querySelector(`tr[data-mac="${CSS.escape(mac)}"]`);
    if (row) {
      row.classList.add('is-search-match');
      setTimeout(() => row.classList.remove('is-search-match'), 2000);
    }
  }

  updateNetworks(networks) {
    const select = this.container.querySelector(`#${this.id}-network`);
    if (!select) return;
    const current = this.filters.network;
    select.innerHTML = '<option value="">All networks</option>' + networks.map(network =>
      `<option value="${this.escapeHtml(network)}">${this.escapeHtml(network)}</option>`).join('');
    select.value = networks.includes(current) ? current : '';
    this.filters.network = select.value;
  }

  matches(client) {
    if (client.hidden && !this.filters.showHidden) return false;
    if (this.filters.presence === 'present' && client.presence === 'offline') return false;
    if (this.filters.presence === 'online' && client.presence !== 'online') return false;
    if (this.filters.network && client.network !== this.filters.network) return false;
    if (!this.filters.text) return true;
    const haystack = [
      client.name, client.leaseHostname, client.mac, client.vendor,
      ...(client.ipv4 || []), ...(client.ipv6 || []), client.network, client.device
    ].filter(Boolean).join(' ').toLowerCase();
    return haystack.includes(this.filters.text);
  }

  sortValue(client, key) {
    switch (key) {
      case 'presence': return { online: 0, idle: 1, offline: 2 }[client.presence] ?? 3;
      case 'ipv4': return this.ipv4Number((client.ipv4 || [])[0]);
      case 'ipv6': return (client.ipv6 || [])[0] || '\uffff';
      case 'lease': return client.lease?.expires || (client.reservation ? 'reserved' : '\uffff');
      case 'lastSeen': return client.lastSeen ? -Date.parse(client.lastSeen) : Infinity;
      case 'name': return (client.name || '\uffff').toLowerCase();
      default: return String(client[key] || '\uffff').toLowerCase();
    }
  }

  ipv4Number(address) {
    if (!address) return Infinity;
    return address.split('.').reduce((total, octet) => total * 256 + Number(octet), 0);
  }

  compare(a, b) {
    const left = this.sortValue(a, this.sort.key);
    const right = this.sortValue(b, this.sort.key);
    if (left < right) return -this.sort.direction;
    if (left > right) return this.sort.direction;
    return this.ipv4Number((a.ipv4 || [])[0]) - this.ipv4Number((b.ipv4 || [])[0]) || a.mac.localeCompare(b.mac);
  }

  relativeTime(iso) {
    if (!iso) return '--';
    const seconds = Math.max(0, (Date.now() - Date.parse(iso)) / 1000);
    if (seconds < 90) return 'now';
    if (seconds < 3600) return `${Math.round(seconds / 60)}m ago`;
    if (seconds < 86400) return `${Math.round(seconds / 3600)}h ago`;
    return `${Math.round(seconds / 86400)}d ago`;
  }

  leaseCell(client) {
    if (client.lease) {
      const kind = client.reservation ? 'reserved' : 'dynamic';
      const expires = client.lease.expires ? `until ${new Date(client.lease.expires).toLocaleString()}` : 'no expiry';
      return `<span class="clients-tag">${kind}</span><div class="clients-dim">${this.escapeHtml(expires)}</div>`;
    }
    if (client.reservation) {
      return '<span class="clients-tag">reserved</span><div class="clients-dim">no active lease</div>';
    }
    return '<span class="clients-dim">no lease</span>';
  }

  renderRows() {
    const rows = this.clients.filter(client => this.matches(client)).sort((a, b) => this.compare(a, b));
    this.updateElement(`#${this.id}-count`, `${rows.length} of ${this.clients.length}`);
    this.container.querySelectorAll('.clients-sort').forEach(button => {
      const active = button.dataset.sort === this.sort.key;
      button.classList.toggle('is-active', active);
      button.querySelector('.clients-sort-mark').textContent = active ? (this.sort.direction > 0 ? ' ▲' : ' ▼') : '';
    });

    if (!rows.length) {
      this.updateHTML(`#${this.id}-rows`,
        `<tr><td colspan="${this.columns.length}" class="clients-empty">No clients match the filters</td></tr>`);
      return;
    }

    const presenceLabel = { online: 'online', idle: 'idle', offline: 'offline' };
    const presenceClass = { online: 'status-up', idle: 'status-warning', offline: 'status-down' };
    this.updateHTML(`#${this.id}-rows`, rows.map(client => {
      const name = client.name
        ? `${this.escapeHtml(client.name)}${client.nameSource === 'lease' ? '<div class="clients-dim">from lease</div>' : ''}`
        : '<span class="clients-dim">No hostname</span>';
      const role = client.role !== 'client' ? ` <span class="clients-tag">${this.escapeHtml(client.role)}</span>` : '';
      const network = client.network
        ? `${this.escapeHtml(client.network)}${client.vlanId != null ? ` <span class="clients-tag">VLAN ${this.escapeHtml(client.vlanId)}</span>` : ''}`
          + (client.device && client.device !== client.network ? `<div class="clients-dim">${this.escapeHtml(client.device)}</div>` : '')
        : '<span class="clients-dim">--</span>';
      const ipv6 = (client.ipv6 || []).filter(address => !address.toLowerCase().startsWith('fe80:'));
      const firstSeen = client.firstSeen ? `first ${new Date(client.firstSeen).toLocaleDateString()}` : '';
      return `<tr data-mac="${this.escapeHtml(client.mac)}">
        <td>${name}${role}</td>
        <td><code>${this.escapeHtml(client.mac)}</code><div class="clients-dim">${this.escapeHtml(client.vendor || 'Unknown vendor')}</div></td>
        <td>${(client.ipv4 || []).map(address => `<code>${this.escapeHtml(address)}</code>`).join('<br>') || '<span class="clients-dim">--</span>'}</td>
        <td>${ipv6.map(address => `<code>${this.escapeHtml(address)}</code>`).join('<br>') || '<span class="clients-dim">--</span>'}</td>
        <td>${network}</td>
        <td>${this.leaseCell(client)}</td>
        <td><span class="status-badge ${presenceClass[client.presence] || ''}">${presenceLabel[client.presence] || '--'}</span></td>
        <td title="${this.escapeHtml(client.lastSeen || '')}">${this.escapeHtml(this.relativeTime(client.lastSeen))}<div class="clients-dim">${this.escapeHtml(firstSeen)}</div></td>
      </tr>`;
    }).join(''));
  }
}

window.ClientsWidget = ClientsWidget;
