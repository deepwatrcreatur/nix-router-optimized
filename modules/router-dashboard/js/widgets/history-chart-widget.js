/**
 * History Chart Widget
 * One named chart from /api/charts (fixed Prometheus queries on the server)
 * with a 1h / 6h / 24h / 7d range picker.
 */
class HistoryChartWidget extends BaseWidget {
  constructor(config = {}) {
    super(config);
    this.chartName = config.chart;
    this.title = config.title || 'History';
    this.ranges = [ '1h', '6h', '24h', '7d' ];
    this.range = this.loadRange(config.range || '24h');
    this.chart = null;
    this.requestSerial = 0;
    this.palette = [ '#10b981', '#3b82f6', '#f59e0b', '#ef4444', '#8b5cf6', '#14b8a6' ];
  }

  get rangeStorageKey() {
    return `router-dashboard-chart-range:${this.id}`;
  }

  loadRange(fallback) {
    try {
      const saved = localStorage.getItem(this.rangeStorageKey);
      return this.ranges.includes(saved) ? saved : fallback;
    } catch {
      return fallback;
    }
  }

  getMarkup() {
    const buttons = this.ranges.map(range =>
      `<button type="button" class="history-range-btn${range === this.range ? ' is-active' : ''}" data-range="${range}" aria-pressed="${range === this.range}">${range}</button>`
    ).join('');
    return `
      <div class="widget-header">
        <h2>${this.title}</h2>
        <div class="history-range" role="group" aria-label="Time range">${buttons}</div>
      </div>
      <div class="widget-body no-padding">
        <div class="history-chart-container">
          <canvas id="${this.id}-chart"></canvas>
          <div class="history-chart-message" id="${this.id}-message" hidden></div>
        </div>
      </div>
    `;
  }

  onMounted() {
    this.container.querySelectorAll('.history-range-btn').forEach(button => {
      button.addEventListener('click', () => this.setRange(button.dataset.range));
    });
  }

  setRange(range) {
    if (!this.ranges.includes(range) || range === this.range) return;
    this.range = range;
    try {
      localStorage.setItem(this.rangeStorageKey, range);
    } catch {
      // Storage may be unavailable; the choice lasts for this page view.
    }
    this.container.querySelectorAll('.history-range-btn').forEach(button => {
      button.classList.toggle('is-active', button.dataset.range === range);
      button.setAttribute('aria-pressed', String(button.dataset.range === range));
    });
    this.onTick();
  }

  formatValue(value, unit) {
    if (value == null || Number.isNaN(value)) return '--';
    switch (unit) {
      case 'bps': {
        const units = [ 'bit/s', 'kbit/s', 'Mbit/s', 'Gbit/s', 'Tbit/s' ];
        let scaled = Math.abs(value);
        let index = 0;
        while (scaled >= 1000 && index < units.length - 1) {
          scaled /= 1000;
          index += 1;
        }
        return `${(Math.sign(value) * scaled).toFixed(scaled >= 100 || index === 0 ? 0 : 1)} ${units[index]}`;
      }
      case 'ms':
        return `${value.toFixed(value >= 100 ? 0 : 1)} ms`;
      case 'percent':
        return `${value.toFixed(value >= 10 ? 0 : 1)}%`;
      default:
        return Number.isInteger(value) ? String(value) : value.toFixed(1);
    }
  }

  formatTimestamp(ts) {
    const date = new Date(ts * 1000);
    if (this.range === '7d') {
      return date.toLocaleString([], { weekday: 'short', hour: '2-digit', minute: '2-digit' });
    }
    return date.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  }

  showMessage(text) {
    const message = document.getElementById(`${this.id}-message`);
    if (!message) return;
    message.textContent = text || '';
    message.hidden = !text;
  }

  async onTick() {
    if (!this.chartName) return;
    const serial = ++this.requestSerial;
    let data;
    try {
      const params = new URLSearchParams({ chart: this.chartName, range: this.range });
      data = await this.fetchAPI(`/charts?${params}`);
    } catch (error) {
      if (serial !== this.requestSerial) return;
      // Clear the old series: left behind the message it would pass as current.
      this.hideLoading();
      this.showMessage(error.message);
      this.renderChart({}, []);
      return;
    }
    // A range switch while a slower request was in flight: keep the newest.
    if (serial !== this.requestSerial) return;
    this.hideLoading();

    if (!data.available) {
      this.showMessage(data.message || 'No data');
      this.renderChart(data, []);
      return;
    }
    const hasPoints = (data.series || []).some(series => series.points.length > 0);
    this.showMessage(hasPoints ? '' : 'No samples in this range yet');
    this.renderChart(data, data.series || []);
  }

  themeColor(name, fallback) {
    const value = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
    return value || fallback;
  }

  renderChart(data, series) {
    const ctx = document.getElementById(`${this.id}-chart`);
    if (!ctx || !window.Chart) return;
    this.unit = data.unit;
    // Theme tokens, so axis and legend text stay readable on the light theme.
    const muted = this.themeColor('--text-muted', '#94a3b8');
    const primary = this.themeColor('--text-primary', '#cbd5e1');
    const border = this.themeColor('--border-subtle', 'rgba(148, 163, 184, 0.1)');

    // One shared axis: every step from start to end, so series with gaps
    // line up and missing samples show as breaks rather than joined lines.
    const labels = [];
    if (data.start != null && data.end != null && data.step) {
      for (let ts = data.start; ts <= data.end; ts += data.step) labels.push(ts);
    }
    const datasets = series.map((entry, index) => {
      const byTs = new Map(entry.points.map(([ts, value]) => [ ts, value ]));
      const color = this.palette[index % this.palette.length];
      return {
        label: entry.name,
        data: labels.map(ts => (byTs.has(ts) ? byTs.get(ts) : null)),
        borderColor: color,
        backgroundColor: `${color}1a`,
        fill: series.length === 1,
        spanGaps: false,
        tension: 0.3,
        pointRadius: 0,
        borderWidth: 2
      };
    });

    if (this.chart) {
      this.chart.data.labels = labels;
      this.chart.data.datasets = datasets;
      this.chart.options.scales.x.ticks.color = muted;
      this.chart.options.scales.y.ticks.color = muted;
      this.chart.options.scales.y.grid.color = border;
      this.chart.options.plugins.legend.labels.color = primary;
      this.chart.update('none');
      return;
    }

    this.chart = new Chart(ctx, {
      type: 'line',
      data: { labels, datasets },
      options: {
        responsive: true,
        maintainAspectRatio: false,
        animation: { duration: 0 },
        interaction: { intersect: false, mode: 'index' },
        scales: {
          x: {
            grid: { display: false },
            ticks: {
              color: muted,
              maxTicksLimit: 6,
              maxRotation: 0,
              callback: (_value, index) => this.formatTimestamp(this.chart ? this.chart.data.labels[index] : labels[index])
            }
          },
          y: {
            beginAtZero: true,
            grid: { color: border },
            ticks: { color: muted, callback: value => this.formatValue(value, this.unit) }
          }
        },
        plugins: {
          legend: {
            display: true,
            labels: { color: primary, boxWidth: 12 }
          },
          tooltip: {
            backgroundColor: 'rgba(15, 23, 42, 0.9)',
            titleColor: '#e2e8f0',
            bodyColor: '#e2e8f0',
            borderColor: '#334155',
            borderWidth: 1,
            callbacks: {
              title: items => (items.length ? this.formatTimestamp(this.chart.data.labels[items[0].dataIndex]) : ''),
              label: context => `${context.dataset.label}: ${this.formatValue(context.raw, this.unit)}`
            }
          }
        }
      }
    });
  }

  onDestroy() {
    super.onDestroy();
    if (this.chart) {
      this.chart.destroy();
      this.chart = null;
    }
  }
}

window.HistoryChartWidget = HistoryChartWidget;
