// Unit tests for js/global-search.js's pure functions: node --test test_global_search.js
const assert = require('node:assert/strict');
const test = require('node:test');
const { buildItems, searchItems, scoreItem } = require('../js/global-search.js');

const data = {
  clients: [
    { mac: '00:11:32:00:00:42', name: 'nas', leaseHostname: 'nas', ipv4: ['10.0.10.100'], ipv6: ['2001:db8::42'], vendor: 'Synology Incorporated', network: 'lan', device: 'eth2' },
    { mac: 'ea:04:15:96:28:73', name: null, ipv4: ['10.0.10.101'], vendor: 'Private (randomised MAC)', network: 'lan', hidden: true }
  ],
  interfaces: [{ device: 'eth1', label: 'WAN', role: 'wan' }, { device: 'eth2', label: 'LAN', role: 'lan' }],
  inventory: {
    interfaces: [{ device: 'eth2', name: 'lan', role: 'lan' }, { device: 'wg0', name: 'vpn', role: 'vpn' }],
    hosts: [{ id: 'host:printer', label: 'Printer', hostname: 'printer', ipv4Address: '10.0.10.30', macAddress: 'aa:bb:cc:dd:ee:30' }],
    subnets: [{ label: 'lan', cidr: '10.0.10.0/24', gatewayAddress: '10.0.10.1' }]
  },
  services: [{ name: 'kea-dhcp4-server', systemdUnit: 'kea-dhcp4-server.service', status: 'failed' }],
  events: [{ kind: 'unit-failed', severity: 'E', title: 'kea-dhcp4-server.service failed', detail: 'result: exit-code', unit: 'kea-dhcp4-server.service', ts: 1 }],
  widgets: [{ id: 'gateway', title: 'Gateway Health', page: 'overview' }, { id: 'clients-table', title: 'Clients', page: 'clients' }]
};
const items = buildItems(data);
const kinds = groups => groups.map(group => group.kind);
const labels = group => group.items.map(item => item.label);

test('a client is found by MAC, IPv4, IPv6, vendor and name', () => {
  for (const query of ['00:11:32', '10.0.10.100', '2001:db8::42', 'synology', 'NAS']) {
    const groups = searchItems(items, query);
    const clients = groups.find(group => group.kind === 'client');
    assert.ok(clients, query);
    assert.deepEqual(labels(clients), ['nas'], query);
  }
});

test('a client without a name is labelled by its MAC and jumps to its row', () => {
  const [clients] = searchItems(items, 'randomised');
  assert.equal(clients.items[0].label, 'ea:04:15:96:28:73');
  assert.equal(clients.items[0].detail, '10.0.10.101 · Private (randomised MAC)');
  assert.deepEqual(
    { page: clients.items[0].page, widget: clients.items[0].widget, focus: clients.items[0].focus },
    { page: 'clients', widget: 'clients-table', focus: { mac: 'ea:04:15:96:28:73', hidden: true } }
  );
});

test('results are grouped by kind in a fixed order', () => {
  const groups = searchItems(items, 'kea');
  assert.deepEqual(kinds(groups), ['service', 'event']);
  assert.equal(groups[1].label, 'Recent events');
  assert.equal(groups[1].items[0].widget, 'activity');
});

test('interfaces from config and inventory appear once each', () => {
  const interfaces = items.filter(item => item.kind === 'interface').map(item => item.label);
  assert.deepEqual(interfaces, ['eth1', 'eth2', 'wg0']);
  const [group] = searchItems(items, 'wan');
  assert.equal(group.kind, 'interface');
  assert.equal(group.items[0].widget, 'iface-eth1');
});

test('a configured interface opens its widget; an inventory-only one, the inventory', () => {
  const byLabel = Object.fromEntries(items.filter(item => item.kind === 'interface').map(item => [item.label, item]));
  assert.deepEqual([byLabel.eth2.page, byLabel.eth2.widget, byLabel.eth2.focus], ['network', 'iface-eth2', undefined]);
  assert.deepEqual([byLabel.wg0.page, byLabel.wg0.widget, byLabel.wg0.focus],
    ['inventory', 'inventory-browser', { view: 'interfaces', text: 'wg0' }]);
});

test('services and widgets jump to their widget', () => {
  const service = searchItems(items, 'kea-dhcp4-server').find(group => group.kind === 'service').items[0];
  assert.deepEqual([service.page, service.widget], ['services', 'services']);
  const widget = searchItems(items, 'gateway health').find(group => group.kind === 'widget').items[0];
  assert.deepEqual([widget.page, widget.widget], ['overview', 'gateway']);
  // Widgets also match on their page name.
  assert.deepEqual(labels(searchItems(items, 'overview').find(group => group.kind === 'widget')), ['Gateway Health']);
});

test('inventory hosts and subnets focus the inventory filter', () => {
  const groups = searchItems(items, '10.0.10.30');
  const inventory = groups.find(group => group.kind === 'inventory');
  assert.deepEqual(labels(inventory), ['Printer']);
  // The id lets the inventory select this host, not one whose address contains it.
  assert.deepEqual(inventory.items[0].focus, { view: 'hosts', text: '10.0.10.30', id: 'host:printer' });
  const subnet = searchItems(items, '10.0.10.0/24').find(group => group.kind === 'inventory');
  assert.equal(subnet.items[0].focus, '10.0.10.0/24');
});

test('every word must match, and better label matches rank first', () => {
  assert.equal(scoreItem({ label: 'Gateway Health' }, 'gateway'), 3);
  assert.equal(scoreItem({ label: 'Gateway Health' }, 'gateway health'), 4);
  assert.equal(scoreItem({ label: 'Gateway Health' }, 'health'), 2);
  assert.equal(scoreItem({ label: 'x', keywords: ['gateway'] }, 'gateway'), 1);
  assert.equal(scoreItem({ label: 'Gateway Health' }, 'gateway nope'), 0);
  assert.equal(scoreItem({ label: 'Gateway Health' }, '   '), 0);
});

test('at most six results per group', () => {
  const many = Array.from({ length: 10 }, (_, i) => ({ kind: 'client', label: `host-${i}` }));
  const [group] = searchItems(many, 'host');
  assert.equal(group.items.length, 6);
});

test('missing sources add nothing', () => {
  assert.deepEqual(buildItems({}), []);
  assert.deepEqual(searchItems(buildItems({ inventory: {} }), 'x'), []);
});
