const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const web = path.join(__dirname, '../web');
const tile = { z: 15, x: 1, y: 1 };
const display = { z: 16, x: 2, y: 2 };
// One named v2 layer with one point (MoveTo 1,1), and extent 4096.
const layerBytes = [10, 1, 97, 18, 7, 24, 1, 34, 3, 9, 2, 2, 40, 128, 32, 120, 2];
const protobuf = bytes => [26, bytes.length, ...bytes];
const good = protobuf(layerBytes);

function setup() {
  // Load the real Protomaps build. Only Leaflet/DOM rendering and I/O are stubbed.
  const requests = [];
  const timers = new Map();
  let now = 0;
  let nextTimer = 0;
  const context = vm.createContext({
    window: {},
    L: {
      GridLayer: EventEmitter,
      setOptions(layer, options) { layer.options = options; },
    },
    document: { createElement: () => ({ getContext: () => ({}) }) },
    TextDecoder, TextEncoder, AbortController, DOMException,
    performance: { now: () => now },
    setTimeout: (callback, delay) => {
      timers.set(++nextTimer, { callback, at: now + delay });
      return nextTimer;
    },
    clearTimeout: id => timers.delete(id),
    fetch: (_, { signal }) => new Promise(resolve => requests.push({ resolve, signal })),
  });
  for (const file of ['vendor/protomaps-leaflet.js', 'basemap.js']) {
    vm.runInContext(fs.readFileSync(path.join(web, file), 'utf8'), context);
  }
  let x = 512;
  const map = new EventEmitter();
  map.getZoom = () => 16;
  map.getPixelBounds = () => ({ min: { x, y: 512 }, max: { x: x + 256, y: 768 } });
  return {
    context, map,
    pan: to => { x = to; map.emit('moveend'); },
    respond: ({ status = 200, type = 'application/x-protobuf', body = good, length,
      chunks = [body], onRead = () => {}, onAbort = () => {} } = {}) => {
      const { resolve, signal } = requests.shift();
      signal.addEventListener('abort', onAbort, { once: true });
      let index = 0;
      resolve({
        ok: status >= 200 && status < 300, status,
        headers: new Headers({ 'content-type': type, ...(length === undefined ? {} : { 'content-length': length }) }),
        body: status === 204 ? null : {
          getReader: () => ({
            read: async () => {
              if (index >= chunks.length) return { done: true };
              onRead();
              return { done: false, value: Uint8Array.from(chunks[index++]) };
            },
            releaseLock() {},
          }),
        },
        arrayBuffer: async () => {
          const bytes = new Uint8Array(chunks.reduce((sum, chunk) => sum + chunk.length, 0));
          let offset = 0;
          for (const chunk of chunks) {
            onRead();
            bytes.set(chunk, offset);
            offset += chunk.length;
          }
          return bytes.buffer;
        },
      });
    },
    advance: time => {
      const end = now + time;
      while (true) {
        const [id, timer] = [...timers].sort((a, b) => a[1].at - b[1].at)[0] ?? [];
        if (!timer || timer.at > end) break;
        now = timer.at;
        timers.delete(id);
        timer.callback();
      }
      now = end;
    },
  };
}

function connect(env = setup(), coords = display) {
  const notices = [];
  const layer = env.context.window.createViewerBasemap(env.map, '/{z}/{x}/{y}.mvt',
    value => notices.push(value));
  const cache = layer.views.get('').tileCache;
  const source = cache.source;
  const canvas = { key: `${coords.x}:${coords.y}:${coords.z}` };
  const repainted = [];
  let redraws = 0;
  layer.redraw = () => { redraws++; };
  layer.rerenderTile = key => { repainted.push(key); };
  layer.emit('tileloadstart', { coords, tile: canvas });
  return {
    ...env, layer, source, cache, notices, canvas, repainted,
    redraws: () => redraws,
    evict: () => layer.emit('tileunload', { coords, tile: canvas }),
    request: () => source.get(tile, 512),
    fail: async () => {
      const failed = source.get(tile, 512);
      env.respond({ status: 503 });
      await assert.rejects(failed, { name: 'AbortError' });
    },
  };
}

test('the pinned renderer decodes a non-empty tile and releases its zoom controller', async () => {
  const env = connect();
  const ready = env.request();
  assert.equal(env.source.zoomaborts.length, 1, 'renderer must append synchronously');
  assert.ok(env.source.zoomaborts[0].controller instanceof AbortController);
  env.respond();
  const features = (await ready).get('a');
  assert.equal(features.length, 1);
  assert.equal(features[0].geomType, 1);
  assert.equal(env.source.zoomaborts.length, 0);
});

test('empty 204 and empty 200 tiles do not depend on Content-Type', async () => {
  const env = connect();
  for (const [status, type] of [[204, 'image/png'], [200, 'text/html'], [200, 'image/png']]) {
    const ready = env.request();
    env.respond({ status, type, body: [] });
    assert.equal((await ready).size, 0);
  }
  assert.deepEqual(env.notices, []);
});

test('rejects malformed or mistyped non-empty tiles before painting', async () => {
  const env = connect();
  for (const response of [
    { body: good.slice(0, -1) },
    { body: [60, 104, 116, 109, 108], type: 'text/html' },
    { body: [137, 80, 78, 71], type: 'image/png' },
    { body: protobuf([...layerBytes, 2, 0]) }, // Field number zero, length-delimited.
    { body: protobuf([...layerBytes, 40, 0]) }, // Explicit zero extent.
  ]) {
    const ready = env.request();
    env.respond(response);
    await assert.rejects(ready, { name: 'AbortError' });
  }
  assert.deepEqual(env.notices, [true]);
  assert.equal(env.source.zoomaborts.length, 0);
});

test('checks the declared size before reading and the decoded size before parsing', async () => {
  const env = connect();
  let read = false;
  const declared = env.request();
  env.respond({ length: 8 * 1024 * 1024 + 1, onRead: () => { read = true; } });
  await assert.rejects(declared, { name: 'AbortError' });
  assert.equal(read, false);

  const decoded = env.request();
  env.respond({ body: new Uint8Array(8 * 1024 * 1024 + 1) });
  await assert.rejects(decoded, { name: 'AbortError' });
});

test('aborts a tile at the decoded size limit instead of reading the rest', async () => {
  const env = connect();
  const ready = env.request();
  let reads = 0;
  let aborted = false;
  env.respond({
    length: 1024, // A small encoded body can decode to many more bytes.
    chunks: [new Uint8Array(8 * 1024 * 1024), [0], [0]],
    onRead: () => reads++,
    onAbort: () => { aborted = true; },
  });
  await assert.rejects(ready, { name: 'AbortError' });
  assert.equal(reads, 2);
  assert.equal(aborted, true);
});

test('hides a failed buffered tile while panned away, then retries on return', async () => {
  const env = connect();
  await env.fail();
  assert.deepEqual(env.notices, [true]);
  env.pan(1024);
  env.advance(30000);
  assert.equal(env.redraws(), 0);
  assert.deepEqual(env.notices, [true, false]);
  env.pan(512);
  assert.deepEqual(env.notices, [true, false, true]);
  env.advance(30000);
  assert.equal(env.redraws(), 1);
  const ready = env.request();
  env.respond();
  await ready;
  assert.deepEqual(env.notices, [true, false, true, false]);
});

test('retains an off-screen failure only while its display tile remains buffered', async () => {
  const env = connect();
  const failed = env.request();
  env.pan(1024);
  env.respond({ status: 503 });
  await assert.rejects(failed, { name: 'AbortError' });
  env.advance(30000);
  assert.deepEqual(env.notices, []);
  assert.equal(env.redraws(), 0);
  env.pan(512);
  assert.deepEqual(env.notices, [true]);
  env.evict();
  env.advance(30000);
  assert.deepEqual(env.notices, [true, false]);
  assert.equal(env.redraws(), 0);
});

test('a stale failure after eviction never schedules a redraw', async () => {
  const env = connect();
  const failed = env.request();
  env.pan(1024);
  env.evict();
  env.respond({ status: 503 });
  await assert.rejects(failed, { name: 'AbortError' });
  env.pan(512);
  env.advance(30000);
  assert.deepEqual(env.notices, []);
  assert.equal(env.redraws(), 0);
});

test('replacement tiles keep the notice and bounded exponential backoff', async () => {
  const env = connect();
  let redraws = 0;
  env.layer.redraw = () => {
    env.evict();
    env.layer.emit('tileloadstart', { coords: display, tile: env.canvas });
    redraws++;
  };
  for (const [index, delay] of [2000, 4000, 8000, 16000, 30000, 30000].entries()) {
    await env.fail();
    env.advance(delay - 1);
    assert.equal(redraws, index);
    env.advance(1);
    assert.equal(redraws, index + 1);
    assert.deepEqual(env.notices, [true]);
  }
});

test('shared data remains buffered until its last display tile is evicted', async () => {
  const env = connect();
  const sibling = { ...display, x: display.x + 1 };
  const siblingCanvas = { key: `${sibling.x}:${sibling.y}:${sibling.z}` };
  env.layer.emit('tileloadstart', { coords: sibling, tile: siblingCanvas });
  await env.fail();
  env.evict();
  assert.deepEqual(env.notices, [true]);
  env.layer.emit('tileunload', { coords: sibling, tile: siblingCanvas });
  assert.deepEqual(env.notices, [true, false]);
});

test('coalesces recovery of buffered siblings with a cached tile per failed key', async () => {
  const env = connect();
  const next = { ...tile, x: tile.x + 1 };
  const nextDisplay = { ...display, x: display.x + 2 };
  const nextCanvas = { key: '4:2:16' };
  env.layer.emit('tileloadstart', { coords: nextDisplay, tile: nextCanvas });
  await env.fail();
  const otherFailure = env.cache.get(next);
  env.respond({ status: 503 });
  await assert.rejects(otherFailure, { name: 'AbortError' });
  env.pan(0); // Both failed canvases are buffered but off-screen.
  env.layer.emit('tileloadstart', { coords: { ...display, x: 3 }, tile: { key: '3:2:16' } });
  env.layer.emit('tileloadstart', { coords: { ...display, x: 5 }, tile: { key: '5:2:16' } });
  const ready = env.cache.get(tile);
  const otherReady = env.cache.get(next);
  env.respond();
  env.respond();
  await Promise.all([ready, otherReady]);
  assert.deepEqual(env.repainted, [], 'defer repaints until Protomaps caches the decoded tiles');
  env.advance(0);
  assert.deepEqual(env.repainted, [env.canvas.key, nextCanvas.key]);
  env.advance(30000);
  assert.equal(env.redraws(), 0);
  assert.equal(env.repainted.length, 2);
  assert.equal((await env.cache.get(tile)).get('a').length, 1);
  assert.equal((await env.cache.get(next)).get('a').length, 1);
});

test('a successful replacement and a removed layer do not repaint', async () => {
  const env = connect();
  env.layer.redraw = () => {
    env.evict();
    env.layer.emit('tileloadstart', { coords: display, tile: { key: env.canvas.key } });
  };
  await env.fail();
  env.advance(2000);
  const ready = env.cache.get(tile);
  env.respond();
  await ready;
  env.advance(0);
  assert.deepEqual(env.repainted, []);

  const removing = connect();
  await removing.fail();
  const recovered = removing.cache.get(tile);
  removing.respond();
  await recovered;
  removing.layer.emit('remove');
  removing.advance(30000);
  assert.deepEqual(removing.repainted, []);
});

test('cancelled retry timers do not consume backoff attempts', async () => {
  const env = connect();
  await env.fail();
  for (let i = 0; i < 4; i++) {
    env.pan(1024);
    env.advance(100);
    env.pan(512);
    env.advance(100);
  }
  env.advance(1899);
  assert.equal(env.redraws(), 0);
  env.advance(1);
  assert.equal(env.redraws(), 1);
  await env.fail();
  env.advance(3999);
  assert.equal(env.redraws(), 1);
  env.advance(1);
  assert.equal(env.redraws(), 2);
});

test('a display tile in a wrapped world keeps its native failure visible', async () => {
  const wrapped = 2 ** display.z;
  const env = connect(setup(), { ...display, x: display.x - wrapped });
  env.pan(512 - wrapped * 256);
  await env.fail();
  assert.deepEqual(env.notices, [true]);
  env.advance(1999);
  assert.equal(env.redraws(), 0);
  env.advance(1);
  assert.equal(env.redraws(), 1);
});

test('an incompatible tile source fails at construction', () => {
  const { context, map } = setup();
  vm.runInContext('protomapsL = { leafletLayer: () => ({ views: new Map() }) }', context);
  assert.throws(() => context.window.createViewerBasemap(map, '', () => {}),
    /Incompatible Protomaps tile source/);
});
