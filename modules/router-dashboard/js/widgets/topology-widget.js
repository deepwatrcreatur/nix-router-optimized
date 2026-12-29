/**
 * Network Map Widget
 * The declared wiring as a tree, coloured by what /api/topology last saw.
 * A run of devices with one cable onwards is stacked; every branch moves one
 * column to the right.
 */
class TopologyWidget extends BaseWidget {
  constructor(config = {}) {
    super(config);
    this.title = 'Network Map';
    this.widgetClass = 'widget-full topology-widget';
    this.selected = null;
    this.data = null;
    this.box = { width: 178, height: 38, columnGap: 72, rowGap: 8 };
  }

  escapeHtml(value) {
    return String(value ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  static get stateLabels() {
    return { up: 'up', down: 'DOWN', unreachable: 'cut off', unknown: 'unknown' };
  }

  getMarkup() {
    const legend = Object.entries(TopologyWidget.stateLabels).map(([state, label]) =>
      `<span class="topology-key" data-state="${state}">${label}</span>`).join('');
    return `
      <div class="widget-header">
        <h2>Network Map</h2>
        <span class="status-badge" id="${this.id}-status">--</span>
      </div>
      <div class="widget-body topology-body">
        <div class="topology-legend">${legend}
          <span class="topology-key topology-key-dashed">unmanaged</span>
          <span>? wiring is a guess</span>
        </div>
        <div class="topology-message" id="${this.id}-message" role="status"></div>
        <div class="topology-canvas" id="${this.id}-canvas">Loading...</div>
        <div class="topology-details" id="${this.id}-details" aria-live="polite">Select a device for details.</div>
      </div>
    `;
  }

  onMounted() {
    const canvas = this.container.querySelector(`#${this.id}-canvas`);
    const select = target => {
      const node = target.closest('[data-node]');
      if (!node) return false;
      this.selected = node.dataset.node;
      canvas.querySelectorAll('[data-node]').forEach(element => {
        element.classList.toggle('is-selected', element === node);
        element.setAttribute('aria-pressed', String(element === node));
      });
      this.renderDetails();
      return true;
    };
    canvas.addEventListener('click', event => select(event.target));
    canvas.addEventListener('keydown', event => {
      if ((event.key === 'Enter' || event.key === ' ') && select(event.target)) event.preventDefault();
    });
  }

  async onTick() {
    try {
      const data = await this.fetchAPI('/topology');
      this.data = data.available ? data : null;
      if (!data.available) {
        this.showMessage(data.message || 'Network map unavailable');
        this.setBadge('unknown', '--');
        return;
      }
      const messages = [];
      if (data.stale) messages.push(`Checks have stopped; this map is from ${new Date(data.generatedAt).toLocaleTimeString()}.`);
      if (!data.portsAvailable) messages.push('Switch port states are unavailable, so only pings are used.');
      this.showMessage(messages.join(' '));
      const { down = 0, unreachable = 0, unknown = 0, up = 0 } = data.summary;
      if (data.stale) this.setBadge('unknown', 'STALE');
      else if (down) this.setBadge('down', `${down} DOWN${unreachable ? `, ${unreachable} CUT OFF` : ''}`);
      else this.setBadge('up', `${up} UP${unknown ? `, ${unknown} UNKNOWN` : ''}`);
      // The page polls faster than the server samples.
      if (data.generatedAt === this.drawnSample) return;
      this.drawnSample = data.generatedAt;
      this.renderMap();
      this.renderDetails();
    } catch (error) {
      // Never leave an old map looking current.
      this.setBadge('unknown', 'NO DATA');
      this.showMessage(`Cannot refresh the map: ${error.message}`);
    }
  }

  setBadge(state, text) {
    const badge = this.container.querySelector(`#${this.id}-status`);
    if (!badge) return;
    const classes = { up: 'status-up', down: 'status-down', unknown: 'status-warning' };
    badge.className = `status-badge ${classes[state]}`;
    badge.textContent = text;
    this.container.querySelector(`#${this.id}-canvas`).classList.toggle('is-stale', state === 'unknown');
  }

  showMessage(text) {
    this.updateElement(`#${this.id}-message`, text);
  }

  /** Column and row for every node; rows may be fractional. */
  layout(nodes) {
    const children = new Map(nodes.map(node => [node.id, []]));
    const roots = [];
    nodes.forEach(node => {
      if (node.parent && children.has(node.parent)) children.get(node.parent).push(node.id);
      else roots.push(node.id);
    });
    const size = new Map();
    const measure = id => {
      const total = children.get(id).reduce((sum, child) => sum + measure(child), 0);
      size.set(id, total);
      return Math.max(1, total);
    };
    roots.forEach(measure);
    // Small branches first keeps long ones together at the bottom.
    children.forEach(list => list.sort((a, b) => size.get(a) - size.get(b) || a.localeCompare(b)));

    const chainOf = id => {
      const chain = [id];
      while (children.get(chain[chain.length - 1]).length === 1) {
        chain.push(children.get(chain[chain.length - 1])[0]);
      }
      return chain;
    };
    const height = new Map();
    const heightOf = id => {
      if (!height.has(id)) {
        const chain = chainOf(id);
        const branches = children.get(chain[chain.length - 1]);
        height.set(id, Math.max(chain.length, branches.reduce((sum, child) => sum + heightOf(child), 0)));
      }
      return height.get(id);
    };
    const places = new Map();
    const place = (id, column, top) => {
      const chain = chainOf(id);
      const branches = children.get(chain[chain.length - 1]);
      const total = heightOf(id);
      const start = top + (total - chain.length) / 2;
      chain.forEach((member, index) => places.set(member, { column, row: start + index }));
      let next = top + (total - branches.reduce((sum, child) => sum + heightOf(child), 0)) / 2;
      branches.forEach(child => {
        place(child, column + 1, next);
        next += heightOf(child);
      });
    };
    let top = 0;
    roots.forEach(root => {
      place(root, 0, top);
      top += heightOf(root);
    });
    return { places, rows: top };
  }

  speedLabel(speed) {
    if (!speed) return '';
    return speed >= 1000 ? `${speed / 1000}G` : `${speed}M`;
  }

  linkPath(from, to) {
    const { width, height } = this.box;
    if (from.x === to.x) {
      const [upper, lower] = from.y < to.y ? [from, to] : [to, from];
      const x = from.x + width / 2;
      // Neighbours in a stack join directly; others go round the left side.
      if (lower.y - upper.y <= height + this.box.rowGap + 1) {
        return `M ${x} ${upper.y + height} L ${x} ${lower.y}`;
      }
      const side = from.x - 16;
      return `M ${from.x} ${upper.y + height / 2} C ${side} ${upper.y + height / 2}, ${side} ${lower.y + height / 2}, ${from.x} ${lower.y + height / 2}`;
    }
    const [left, right] = from.x < to.x ? [from, to] : [to, from];
    const startX = left.x + width;
    const startY = left.y + height / 2;
    const endY = right.y + height / 2;
    const middle = right.x - this.box.columnGap / 2;
    return `M ${startX} ${startY} C ${middle} ${startY}, ${middle} ${endY}, ${right.x} ${endY}`;
  }

  renderMap() {
    const { nodes, links } = this.data;
    const { width, height, columnGap, rowGap } = this.box;
    const { places, rows } = this.layout(nodes);
    const spots = new Map([...places].map(([id, spot]) => [id, {
      x: 24 + spot.column * (width + columnGap),
      y: 8 + spot.row * (height + rowGap)
    }]));
    const columns = Math.max(...[...places.values()].map(spot => spot.column)) + 1;
    const totalWidth = 32 + columns * (width + columnGap) - columnGap;
    const totalHeight = 16 + rows * (height + rowGap) - rowGap;

    const lines = links.map(link => {
      const from = spots.get(link.from);
      const to = spots.get(link.to);
      if (!from || !to) return '';
      const speed = this.speedLabel(link.speedMbps);
      const title = `${link.from}${link.fromPort ? ` ${link.fromPort}` : ''} to ${link.to}${link.toPort ? ` ${link.toPort}` : ''}: `
        + `${TopologyWidget.stateLabels[link.state] || link.state}${speed ? `, ${speed}` : ''}${link.label ? ` (${link.label})` : ''}`;
      const branch = !link.extra && from.x < to.x;
      const caption = [link.fromPort, speed].filter(Boolean).join(' · ');
      const text = branch && caption
        ? `<text class="topology-port" x="${to.x - 5}" y="${to.y + height / 2 - 5}" text-anchor="end">${this.escapeHtml(caption)}</text>`
        : '';
      return `<g class="topology-link${link.extra ? ' is-extra' : ''}" data-state="${this.escapeHtml(link.state)}">
        <title>${this.escapeHtml(title)}</title><path d="${this.linkPath(from, to)}"/>${text}</g>`;
    }).join('');

    // Drawn column by column, so Tab moves through the map as it is read.
    const ordered = [...nodes].sort((a, b) => {
      const [left, right] = [spots.get(a.id), spots.get(b.id)];
      return left.x - right.x || left.y - right.y;
    });
    const boxes = ordered.map(node => {
      const { x, y } = spots.get(node.id);
      const state = TopologyWidget.stateLabels[node.state] || node.state;
      const label = node.label.length > 22 ? `${node.label.slice(0, 21)}…` : node.label;
      const classes = ['topology-node'];
      if (!node.managed) classes.push('is-unmanaged');
      if (node.id === this.selected) classes.push('is-selected');
      return `<g class="${classes.join(' ')}" data-node="${this.escapeHtml(node.id)}" data-state="${this.escapeHtml(node.state)}"
          transform="translate(${x} ${y})" tabindex="0" role="button" aria-pressed="${node.id === this.selected}"
          aria-label="${this.escapeHtml(`${node.label}, ${node.kind}, ${state}`)}">
        <title>${this.escapeHtml(`${node.label}: ${state}. ${node.reason}`)}</title>
        <rect width="${width}" height="${height}" rx="5"/>
        <circle cx="13" cy="13" r="4"/>
        <text class="topology-name" x="23" y="17">${this.escapeHtml(label)}</text>
        <text class="topology-sub" x="23" y="31">${this.escapeHtml(node.kind)} · ${this.escapeHtml(state)}</text>
        ${node.confirmed ? '' : `<text class="topology-guess" x="${width - 9}" y="31" text-anchor="end">?</text>`}
      </g>`;
    }).join('');

    // Redrawing drops keyboard focus and scroll position; put them back.
    const canvas = this.container.querySelector(`#${this.id}-canvas`);
    const focused = canvas.contains(document.activeElement) ? document.activeElement.dataset.node : null;
    const { scrollLeft, scrollTop } = canvas;
    canvas.innerHTML = `<svg width="${totalWidth}" height="${totalHeight}" viewBox="0 0 ${totalWidth} ${totalHeight}"
      role="group" aria-label="Network map">${lines}${boxes}</svg>`;
    canvas.scrollLeft = scrollLeft;
    canvas.scrollTop = scrollTop;
    if (focused) canvas.querySelector(`[data-node="${CSS.escape(focused)}"]`)?.focus({ preventScroll: true });
  }

  renderDetails() {
    const node = this.data?.nodes.find(entry => entry.id === this.selected);
    if (!node) return;
    const cables = this.data.links.filter(link => link.from === node.id || link.to === node.id).map(link => {
      const own = link.from === node.id;
      const other = own ? link.to : link.from;
      const port = own ? link.fromPort : link.toPort;
      const otherPort = own ? link.toPort : link.fromPort;
      return `<li data-state="${this.escapeHtml(link.state)}">${this.escapeHtml(port ? `${port} → ` : '→ ')}${this.escapeHtml(other)}${this.escapeHtml(otherPort ? ` ${otherPort}` : '')}: ${this.escapeHtml(TopologyWidget.stateLabels[link.state] || link.state)}${link.speedMbps ? `, ${this.speedLabel(link.speedMbps)}` : ''}${link.label ? ` (${this.escapeHtml(link.label)})` : ''}</li>`;
    }).join('');
    this.updateHTML(`#${this.id}-details`, `
      <strong>${this.escapeHtml(node.label)}</strong> ${node.address ? `<code>${this.escapeHtml(node.currentAddress || node.address)}</code>` : ''}
        ${node.currentAddress && node.currentAddress !== node.address ? `(declared ${this.escapeHtml(node.address)})` : ''}
      <div>${this.escapeHtml(TopologyWidget.stateLabels[node.state] || node.state)} since at least ${this.escapeHtml(new Date(node.since).toLocaleString())}.
        ${this.escapeHtml(node.reason)}${node.inferred ? ' (inferred)' : ''}.</div>
      ${node.confirmed ? '' : '<div>The wiring of this device is a guess and has not been confirmed.</div>'}
      ${node.note ? `<div>${this.escapeHtml(node.note)}</div>` : ''}
      <ul>${cables}</ul>`);
  }
}

window.TopologyWidget = TopologyWidget;
