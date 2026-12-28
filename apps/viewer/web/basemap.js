// Ten real z15 London tiles were 21–170 kB decoded. Allow dense tiles ample
// headroom, but do not hand an unbounded payload to the renderer.
const maxTileBytes = 8 * 1024 * 1024;

async function readTileBody(body, abort) {
  if (!body) return new ArrayBuffer(0);
  const reader = body.getReader();
  const chunks = [];
  let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > maxTileBytes) {
        abort();
        throw new Error('MVT tile is too large');
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes.buffer;
}

/* Keep the pinned renderer's MVT decoder. Check the protobuf envelope first:
 * its decoder can silently ignore an invalid tile or a truncated empty layer. */
function checkTile(data) {
  const bytes = new Uint8Array(data);
  let offset = 0;
  function read(end, maxBytes = 5) {
    let value = 0;
    for (let i = 0; i < maxBytes && offset < end; i++) {
      const byte = bytes[offset++];
      value += (byte & 127) * 128 ** i;
      if (byte < 128) return value;
    }
    throw new Error('Invalid MVT varint');
  }
  function lengthEnd(end) {
    const size = read(end);
    if (size > end - offset) throw new Error('Truncated MVT field');
    return offset + size;
  }
  while (offset < bytes.length) {
    if (read(bytes.length) !== 26) throw new Error('Expected an MVT layer');
    const end = lengthEnd(bytes.length);
    let name = false;
    let version = false;
    while (offset < end) {
      const tag = read(end);
      if (tag < 8) throw new Error('Invalid MVT field number');
      if (tag === 10) {
        const nameEnd = lengthEnd(end);
        name = nameEnd > offset;
        offset = nameEnd;
      } else if (tag === 120) {
        const value = read(end);
        version = value === 1 || value === 2;
      } else if (tag === 40) {
        if (read(end) === 0) throw new Error('Invalid MVT extent');
      } else if ((tag & 7) === 2) {
        offset = lengthEnd(end);
      } else if ((tag & 7) === 0) {
        read(end, 10);
      } else if ((tag & 7) === 1) {
        offset += 8;
      } else if ((tag & 7) === 5) {
        offset += 4;
      } else {
        throw new Error('Invalid MVT layer field');
      }
    }
    if (offset !== end || !name || !version) throw new Error('Invalid MVT layer');
  }
}

window.createViewerBasemap = function (map, url, onUnavailable) {
  const maxDataZoom = 15;
  const levelDiff = 1;
  let disposed = false;
  let notice = false;
  let retry = 0;
  let repaint = 0;
  let delay = 2000;
  let redrawing = false;
  const requests = new Set();
  const buffered = new Map();
  const failures = new Map();
  const recovered = new Map();
  // The renderer ignores AbortError without logging or caching that result.
  const unavailableTile = () => new DOMException('Tile unavailable', 'AbortError');
  const source = {
    async getZxy(z, x, y, zoomSignal) {
      if (disposed || z > maxDataZoom || zoomSignal?.aborted) throw unavailableTile();
      const controller = new AbortController();
      const abort = () => controller.abort();
      zoomSignal?.addEventListener('abort', abort, { once: true });
      requests.add(controller);
      const timeout = setTimeout(abort, 10000);
      try {
        const response = await fetch(url.replace('{z}', z).replace('{x}', x).replace('{y}', y), {
          signal: controller.signal,
          referrerPolicy: 'no-referrer',
        });
        if (!response.ok) throw new Error(`Tile HTTP ${response.status}`);
        if (Number(response.headers.get('Content-Length')) > maxTileBytes) {
          abort();
          throw new Error('MVT tile is too large');
        }
        const data = await readTileBody(response.body, abort);
        if (data.byteLength === 0) return { data }; // Includes HTTP 204.
        const type = response.headers.get('Content-Type')?.toLowerCase() ?? '';
        if (type.startsWith('image/') || type.includes('html')) {
          throw new Error('Unexpected tile content type');
        }
        checkTile(data);
        return { data };
      } finally {
        clearTimeout(timeout);
        requests.delete(controller);
        zoomSignal?.removeEventListener('abort', abort);
      }
    },
  };
  const layer = protomapsL.leafletLayer({
    url: source, maxDataZoom, levelDiff, maxZoom: 19, flavor: 'light', lang: 'en',
    keepBuffer: 1, updateWhenIdle: true,
    attribution: '<a href="https://protomaps.com" rel="noreferrer">Protomaps</a> · <a href="https://www.openstreetmap.org/copyright" rel="noreferrer">© OpenStreetMap contributors</a>',
  });

  function visible({ z, x, y }) {
    const zoom = Math.round(map.getZoom());
    if (z !== Math.min(maxDataZoom, Math.max(0, zoom - levelDiff))) return false;
    const bounds = map.getPixelBounds();
    const size = 256 * 2 ** (zoom - z);
    const minX = Math.floor(bounds.min.x / size);
    const maxX = Math.ceil(bounds.max.x / size) - 1;
    const world = 2 ** z;
    // Visible x coordinates can be outside the first world; data x is wrapped.
    const wrappedX = x + Math.ceil((minX - x) / world) * world;
    return wrappedX <= maxX && y >= Math.floor(bounds.min.y / size)
      && y < Math.ceil(bounds.max.y / size);
  }

  function hasVisibleFailure(retryable = false) {
    for (const { tile, missed } of failures.values()) {
      if ((!retryable || missed.size) && visible(tile)) return true;
    }
    return false;
  }

  function syncNotice(allowRetry = true) {
    const unavailable = hasVisibleFailure();
    if (notice !== unavailable) onUnavailable(notice = unavailable);
    if (!unavailable) {
      clearTimeout(retry);
      retry = 0;
      if (!failures.size) delay = 2000;
    } else if (allowRetry && !retry && hasVisibleFailure(true)) {
      retry = setTimeout(retryVisible, delay);
    }
  }

  function retryVisible() {
    retry = 0;
    if (disposed) return;
    if (hasVisibleFailure(true)) {
      delay = Math.min(delay * 2, 30000);
      // Redraw replaces display tiles synchronously. Keep their failures until
      // the replacement is known; this also keeps the notice steady.
      redrawing = true;
      try {
        layer.redraw();
      } finally {
        redrawing = false;
        for (const key of failures.keys()) {
          if (!buffered.has(key)) failures.delete(key);
        }
      }
    }
    syncNotice(false); // Let a new failure schedule the next retry.
  }

  // The public getZxy input sees bytes, not decode errors. Wrap only this
  // layer's pinned 5.1.0 source to observe decode rejection and release each
  // completed zoom controller, without shipping a fork or decoding twice.
  const view = layer.views?.get?.('');
  const tileCache = view?.tileCache;
  const renderer = tileCache?.source;
  if (typeof view?.dataTileForDisplayTile !== 'function' ||
      typeof tileCache?.cache?.has !== 'function' || typeof layer.rerenderTile !== 'function' ||
      typeof renderer?.get !== 'function' || !Array.isArray(renderer.zoomaborts)) {
    throw new Error('Incompatible Protomaps tile source');
  }
  // Match the pinned TileCache index so a repaint never starts a fetch.
  const keyFor = ({ z, x, y }) => `${x}:${y}:${z}`;
  function displayKey(coords) {
    const { z, x, y } = view.dataTileForDisplayTile(coords).dataTile;
    // Leaflet events carry unwrapped coordinates; rendering gets wrapped x.
    const world = 2 ** z;
    return keyFor({ z, x: ((x % world) + world) % world, y });
  }

  function repaintRecovered() {
    repaint = 0;
    if (disposed) return;
    const zoom = Math.round(map.getZoom());
    const displays = new Set();
    for (const [key, failure] of recovered) {
      const { missed } = failure;
      if (!missed.size) continue;
      if (!tileCache.cache.has(key)) {
        // Under cache pressure, leave the normal bounded retry in charge.
        if (!failures.has(key)) failures.set(key, failure);
        continue;
      }
      for (const [canvas, displayZoom] of missed) {
        if (displayZoom === zoom && canvas.key) displays.add(canvas.key);
      }
    }
    recovered.clear();
    for (const key of displays) layer.rerenderTile(key);
    syncNotice();
  }

  layer.on('tileloadstart', ({ coords, tile }) => {
    const key = displayKey(coords);
    if (!buffered.has(key)) buffered.set(key, new Map());
    buffered.get(key).set(tile, coords.z);
  });
  layer.on('tileunload', ({ coords, tile }) => {
    const key = displayKey(coords);
    const displays = buffered.get(key);
    displays?.delete(tile);
    failures.get(key)?.missed.delete(tile);
    recovered.get(key)?.missed.delete(tile);
    if (!displays?.size) {
      buffered.delete(key);
      if (!redrawing && failures.delete(key)) syncNotice();
    }
  });

  const get = renderer.get.bind(renderer);
  renderer.get = async (tile, size) => {
    const key = keyFor(tile);
    const pending = get(tile, size); // Appends the controller before awaiting.
    const abort = renderer.zoomaborts.at(-1);
    try {
      const decoded = await pending;
      const failure = failures.get(key);
      if (!disposed && failure) {
        failures.delete(key);
        // A regular retry has already removed the old canvases. If a newly
        // exposed sibling recovered the key instead, repaint surviving canvases
        // in one pass after Protomaps saves the decoded tile.
        if (failure.missed.size) {
          recovered.set(key, failure);
          if (!repaint) repaint = setTimeout(repaintRecovered, 0);
        }
        syncNotice();
      }
      return decoded;
    } catch {
      // Keep failures only while at least one display tile still uses them.
      if (!disposed && !abort.controller.signal.aborted && buffered.has(key)) {
        failures.set(key, { tile, missed: new Map(buffered.get(key)) });
        syncNotice();
      }
      throw unavailableTile();
    } finally {
      const index = renderer.zoomaborts.indexOf(abort);
      if (index !== -1) renderer.zoomaborts.splice(index, 1);
    }
  };
  const onMoveEnd = () => syncNotice();
  map.on('moveend', onMoveEnd);
  layer.on('remove', () => {
    disposed = true;
    map.off('moveend', onMoveEnd);
    clearTimeout(retry);
    clearTimeout(repaint);
    for (const controller of requests) controller.abort();
    requests.clear();
    buffered.clear();
    failures.clear();
    recovered.clear();
  });
  return layer;
};
