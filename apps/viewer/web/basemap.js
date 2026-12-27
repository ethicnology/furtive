// Ten real z15 London tiles were 21–170 kB decoded. Allow dense tiles ample
// headroom, but do not hand an unbounded payload to the renderer.
const maxTileBytes = 8 * 1024 * 1024;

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
  let delay = 2000;
  const requests = new Set();
  const failures = new Map();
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
        const data = await response.arrayBuffer();
        if (data.byteLength > maxTileBytes) throw new Error('MVT tile is too large');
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

  function syncNotice() {
    for (const [key, tile] of failures) {
      if (!visible(tile)) failures.delete(key);
    }
    const unavailable = failures.size > 0;
    if (notice !== unavailable) onUnavailable(notice = unavailable);
    if (!unavailable) {
      clearTimeout(retry);
      retry = 0;
      delay = 2000;
    }
  }

  function scheduleRetry() {
    if (!retry) {
      retry = setTimeout(() => {
        retry = 0;
        if (disposed) return;
        syncNotice();
        if (failures.size) layer.redraw();
      }, delay);
      delay = Math.min(delay * 2, 30000);
    }
  }

  // The public getZxy input sees bytes, not decode errors. Wrap only this
  // layer's pinned 5.1.0 source to observe decode rejection and release each
  // completed zoom controller, without shipping a fork or decoding twice.
  const renderer = layer.views?.get?.('')?.tileCache?.source;
  if (typeof renderer?.get !== 'function' || !Array.isArray(renderer.zoomaborts)) {
    throw new Error('Incompatible Protomaps tile source');
  }
  const get = renderer.get.bind(renderer);
  renderer.get = async (tile, size) => {
    const { z, x, y } = tile;
    const key = `${z}/${x}/${y}`;
    const pending = get(tile, size); // Appends the controller before awaiting.
    const abort = renderer.zoomaborts.at(-1);
    try {
      const decoded = await pending;
      if (!disposed && failures.delete(key)) syncNotice();
      return decoded;
    } catch {
      // Source requests may be shared by more than one display tile. Check
      // whether this key still serves the viewport, not when it was started.
      if (!disposed && !abort.controller.signal.aborted && visible(tile)) {
        failures.set(key, tile);
        syncNotice();
        scheduleRetry();
      }
      throw unavailableTile();
    } finally {
      const index = renderer.zoomaborts.indexOf(abort);
      if (index !== -1) renderer.zoomaborts.splice(index, 1);
    }
  };
  map.on('moveend', syncNotice);
  layer.on('remove', () => {
    disposed = true;
    map.off('moveend', syncNotice);
    clearTimeout(retry);
    for (const controller of requests) controller.abort();
    requests.clear();
    failures.clear();
  });
  return layer;
};
