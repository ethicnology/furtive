const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const web = path.join(__dirname, '../web');
const tile = { z: 15, x: 1, y: 1 };

function setup() {
  // Load the real Protomaps build. Only Leaflet/DOM rendering and I/O are stubbed.
  let respond;
  const context = vm.createContext({
    window: {},
    L: {
      GridLayer: class { on() {} },
      setOptions(layer, options) { layer.options = options; },
    },
    document: { createElement: () => ({ getContext: () => ({}) }) },
    TextDecoder, TextEncoder, AbortController, DOMException,
    setTimeout: () => 1, clearTimeout: () => {},
    fetch: () => new Promise(resolve => { respond = resolve; }),
  });
  for (const file of ['vendor/protomaps-leaflet.js', 'basemap.js']) {
    vm.runInContext(fs.readFileSync(path.join(web, file), 'utf8'), context);
  }
  const map = {
    on() {},
    getZoom: () => 16,
    getPixelBounds: () => ({ min: { x: 512, y: 512 }, max: { x: 768, y: 768 } }),
  };
  return { context, map, respond: response => respond(response) };
}

test('the pinned renderer decodes tiles and its zoom controllers are released', async () => {
  const { context, map, respond } = setup();
  const notices = [];
  const layer = context.window.createViewerBasemap(map, '/{z}/{x}/{y}.mvt',
    value => notices.push(value));
  const source = layer.views.get('').tileCache.source;

  const failed = source.get(tile, 512);
  assert.equal(source.zoomaborts.length, 1, 'renderer must append synchronously');
  assert.ok(source.zoomaborts[0].controller instanceof AbortController);
  respond({ ok: false, status: 503 });
  await assert.rejects(failed, { name: 'AbortError' });
  assert.equal(source.zoomaborts.length, 0);
  assert.deepEqual(notices, [true]);

  const ready = source.get(tile, 512);
  respond({ ok: true, status: 204, headers: new Headers(),
    arrayBuffer: async () => new ArrayBuffer(0) });
  assert.equal((await ready).size, 0);
  assert.equal(source.zoomaborts.length, 0);
  assert.deepEqual(notices, [true, false]);
});

test('an incompatible tile source fails at construction', () => {
  const { context, map } = setup();
  vm.runInContext('protomapsL = { leafletLayer: () => ({ views: new Map() }) }', context);
  assert.throws(() => context.window.createViewerBasemap(map, '', () => {}),
    /Incompatible Protomaps tile source/);
});
