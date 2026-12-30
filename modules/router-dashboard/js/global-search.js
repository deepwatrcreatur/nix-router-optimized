/**
 * Global search (Ctrl+K)
 * One box across clients, interfaces, services, inventory, recent events and
 * widgets. Results are grouped by kind; arrow keys move, Enter jumps to the
 * matching page and row. Everything is searched in the browser, over data
 * from the dashboard's own API: nothing leaves the router.
 */
(function (root) {
  const GROUPS = [
    { kind: 'client', label: 'Clients' },
    { kind: 'interface', label: 'Interfaces' },
    { kind: 'service', label: 'Services' },
    { kind: 'inventory', label: 'Inventory' },
    { kind: 'event', label: 'Recent events' },
    { kind: 'widget', label: 'Widgets' }
  ];
  const PER_GROUP = 6;

  function norm(value) {
    return String(value ?? '').toLowerCase();
  }

  /**
   * Score one item against a query: 0 means no match. A label that starts
   * with the query beats one that contains it, which beats a keyword match.
   * Every word of the query must match somewhere.
   */
  function scoreItem(item, query) {
    const words = norm(query).split(/\s+/).filter(Boolean);
    if (!words.length) return 0;
    const label = norm(item.label);
    const haystack = [label, norm(item.detail), ...(item.keywords || []).map(norm)].join('\n');
    if (!words.every(word => haystack.includes(word))) return 0;
    const whole = words.join(' ');
    if (label === whole) return 4;
    if (label.startsWith(whole)) return 3;
    if (label.includes(whole)) return 2;
    return 1;
  }

  /** Matching items grouped by kind, in GROUPS order, best first, at most PER_GROUP each. */
  function searchItems(items, query) {
    const groups = [];
    GROUPS.forEach(group => {
      const matches = items
        .filter(item => item.kind === group.kind)
        .map(item => ({ item, score: scoreItem(item, query) }))
        .filter(entry => entry.score > 0)
        .sort((a, b) => b.score - a.score || norm(a.item.label).localeCompare(norm(b.item.label)))
        .slice(0, PER_GROUP)
        .map(entry => entry.item);
      if (matches.length) groups.push({ kind: group.kind, label: group.label, items: matches });
    });
    return groups;
  }

  /**
   * Search items from API payloads. Each item names where Enter goes:
   * { page, widget, focus } where focus is the value handed to the target
   * widget's focusSearchResult(), if it has one.
   */
  function buildItems(data) {
    const items = [];
    const seenInterfaces = new Set();

    (data.clients || []).forEach(client => {
      const addresses = [...(client.ipv4 || []), ...(client.ipv6 || [])];
      items.push({
        kind: 'client',
        label: client.name || client.mac,
        // The MAC is the label when there is no name; don't say it twice.
        detail: [client.ipv4 && client.ipv4[0], client.name ? client.mac : null, client.vendor].filter(Boolean).join(' · '),
        keywords: [client.mac, client.leaseHostname, client.vendor, client.network, client.device, ...addresses],
        page: 'clients',
        widget: 'clients-table',
        // The flag travels with the result: the table may not have this client yet.
        focus: { mac: client.mac, hidden: Boolean(client.hidden) }
      });
    });

    // Configured interfaces have a widget on Network; the others (VPN links,
    // interfaces left out of the dashboard config) open the inventory's
    // Interfaces view instead.
    const addInterface = (device, label, role, hasWidget) => {
      if (!device || seenInterfaces.has(device)) return;
      seenInterfaces.add(device);
      items.push({
        kind: 'interface',
        label: device,
        detail: [label, role].filter(Boolean).join(' · '),
        keywords: [label, role],
        ...(hasWidget
          ? { page: 'network', widget: `iface-${device}` }
          : { page: 'inventory', widget: 'inventory-browser', focus: { view: 'interfaces', text: device } })
      });
    };
    (data.interfaces || []).forEach(iface => addInterface(iface.device, iface.label, iface.role, true));
    ((data.inventory && data.inventory.interfaces) || []).forEach(iface =>
      addInterface(iface.device, iface.name, iface.role, false));

    (data.services || []).forEach(service => {
      items.push({
        kind: 'service',
        label: service.name,
        detail: [service.status, service.systemdUnit].filter(Boolean).join(' · '),
        keywords: [service.systemdUnit],
        page: 'services',
        widget: 'services'
      });
    });

    const inventory = data.inventory || {};
    (inventory.hosts || []).forEach(host => {
      items.push({
        kind: 'inventory',
        label: host.label || host.hostname || host.ipv4Address,
        detail: [host.ipv4Address, host.macAddress, host.hostname].filter(Boolean).join(' · '),
        keywords: [host.hostname, host.ipv4Address, host.macAddress, host.sourceKind],
        page: 'inventory',
        widget: 'inventory-browser',
        focus: { view: 'hosts', text: host.ipv4Address || host.label, id: host.id }
      });
    });
    (inventory.subnets || []).forEach(subnet => {
      items.push({
        kind: 'inventory',
        label: subnet.label || subnet.cidr,
        detail: [subnet.cidr, subnet.gatewayAddress].filter(Boolean).join(' · '),
        keywords: [subnet.cidr, subnet.gatewayAddress, subnet.dhcpBackend],
        page: 'inventory',
        widget: 'inventory-browser',
        focus: subnet.cidr || subnet.label
      });
    });

    (data.events || []).forEach(event => {
      items.push({
        kind: 'event',
        label: event.title,
        detail: [event.severity, event.detail].filter(Boolean).join(' · '),
        keywords: [event.kind, event.unit, event.interface, event.source],
        page: 'overview',
        widget: 'activity',
        ts: event.ts
      });
    });

    (data.widgets || []).forEach(widget => {
      items.push({
        kind: 'widget',
        label: widget.title,
        detail: widget.page,
        keywords: [widget.id],
        page: widget.page,
        widget: widget.id
      });
    });

    return items;
  }

  class GlobalSearch {
    constructor(options) {
      this.input = options.input;
      this.dashboard = options.dashboard;
      this.cacheMs = options.cacheMs || 30000;
      this.items = [];
      this.loadedAt = 0;
      this.loading = null;
      this.flat = [];
      this.active = -1;
      this.panel = document.createElement('div');
      this.panel.className = 'search-results';
      this.panel.id = 'dashboard-search-results';
      this.panel.setAttribute('role', 'listbox');
      this.panel.hidden = true;
      this.input.setAttribute('role', 'combobox');
      this.input.setAttribute('aria-controls', this.panel.id);
      this.input.setAttribute('aria-expanded', 'false');
      this.input.setAttribute('aria-autocomplete', 'list');
      this.input.parentElement.appendChild(this.panel);
      this.bind();
    }

    bind() {
      this.input.addEventListener('focus', () => this.refresh());
      this.input.addEventListener('input', () => this.render());
      this.input.addEventListener('keydown', event => this.onKeyDown(event));
      this.input.addEventListener('blur', () => setTimeout(() => this.close(), 150));
      this.panel.addEventListener('mousedown', event => {
        const option = event.target.closest('[data-index]');
        if (!option) return;
        event.preventDefault();
        this.activate(Number(option.dataset.index));
      });
      document.addEventListener('keydown', event => {
        if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'k') {
          event.preventDefault();
          this.input.focus();
          this.input.select();
        }
      });
    }

    async fetchJSON(path) {
      const response = await fetch(`/api${path}`);
      if (!response.ok) throw new Error(`${path}: ${response.status}`);
      return response.json();
    }

    refresh() {
      if (this.loading) return this.loading;
      if (Date.now() - this.loadedAt < this.cacheMs) {
        // Refocused with the query still there: show the cached results.
        this.render();
        return null;
      }
      const sources = {
        clients: this.fetchJSON('/clients').then(d => d.clients || []),
        services: this.fetchJSON('/services/status').then(d => (Array.isArray(d) ? d : d.services || [])),
        inventory: this.fetchJSON('/inventory').then(d => (d.available === false ? {} : d)),
        events: this.fetchJSON('/events?hours=24&limit=200').then(d => d.events || [])
      };
      this.loading = Promise.allSettled(Object.values(sources)).then(results => {
        const data = {
          interfaces: (this.dashboard.config && this.dashboard.config.interfaces) || [],
          widgets: this.dashboard.widgets.map(entry => ({
            id: entry.widget.id,
            title: entry.widget.title,
            page: entry.page
          }))
        };
        // A source that fails (no inventory, no journal) just adds nothing.
        Object.keys(sources).forEach((key, index) => {
          if (results[index].status === 'fulfilled') data[key] = results[index].value;
        });
        this.items = buildItems(data);
        this.loadedAt = Date.now();
        this.loading = null;
        // Blurred while loading: keep the results cached, the panel closed.
        if (document.activeElement === this.input) this.render();
      });
      return this.loading;
    }

    escape(value) {
      return String(value ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
    }

    render() {
      const query = this.input.value.trim();
      if (!query) {
        this.close();
        return;
      }
      const groups = searchItems(this.items, query);
      this.flat = groups.flatMap(group => group.items);
      this.active = this.flat.length ? 0 : -1;
      let index = 0;
      const html = groups.map(group => `
        <div class="search-group" role="group" aria-label="${this.escape(group.label)}">
          <div class="search-group-label">${this.escape(group.label)}</div>
          ${group.items.map(item => {
            const i = index++;
            return `<div class="search-option" role="option" id="search-option-${i}" data-index="${i}">
              <span class="search-option-label">${this.escape(item.label)}</span>
              ${item.detail ? `<span class="search-option-detail">${this.escape(item.detail)}</span>` : ''}
            </div>`;
          }).join('')}
        </div>`).join('');
      this.panel.innerHTML = html
        || `<div class="search-empty" role="status" aria-live="polite">${this.loading ? 'Loading…' : 'No matches'}</div>`;
      this.panel.hidden = false;
      // Expanded only when there are options; the empty message is a status.
      this.input.setAttribute('aria-expanded', String(this.flat.length > 0));
      this.highlight();
    }

    highlight() {
      this.panel.querySelectorAll('.search-option').forEach(option => {
        option.classList.toggle('is-active', Number(option.dataset.index) === this.active);
        option.setAttribute('aria-selected', String(Number(option.dataset.index) === this.active));
      });
      if (this.active >= 0) {
        this.input.setAttribute('aria-activedescendant', `search-option-${this.active}`);
        const option = this.panel.querySelector(`[data-index="${this.active}"]`);
        if (option) option.scrollIntoView({ block: 'nearest' });
      } else {
        this.input.removeAttribute('aria-activedescendant');
      }
    }

    onKeyDown(event) {
      if (event.key === 'Escape') {
        this.input.value = '';
        this.close();
        this.input.blur();
        return;
      }
      if (this.panel.hidden || !this.flat.length) return;
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        event.preventDefault();
        const step = event.key === 'ArrowDown' ? 1 : -1;
        this.active = (this.active + step + this.flat.length) % this.flat.length;
        this.highlight();
      } else if (event.key === 'Enter') {
        event.preventDefault();
        this.activate(this.active);
      }
    }

    activate(index) {
      const item = this.flat[index];
      if (!item) return;
      this.close();
      this.input.blur();
      this.dashboard.focusWidget(item.page, item.widget);
      const target = this.dashboard.widgets.find(entry => entry.widget.id === item.widget);
      if (item.focus != null && target && typeof target.widget.focusSearchResult === 'function') {
        target.widget.focusSearchResult(item.focus);
      }
    }

    close() {
      this.panel.hidden = true;
      this.input.setAttribute('aria-expanded', 'false');
      this.input.removeAttribute('aria-activedescendant');
    }
  }

  const api = { GlobalSearch, buildItems, searchItems, scoreItem, GROUPS };
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  } else {
    root.GlobalSearch = GlobalSearch;
  }
})(typeof window !== 'undefined' ? window : globalThis);
