const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { mkdtempSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const path = require('node:path');
const { createInterface } = require('node:readline');
const { setTimeout: sleep } = require('node:timers/promises');
const { after, before, test } = require('node:test');

const root = path.resolve(__dirname, '../../..');
const assets = path.resolve(process.env.VIEWER_BUILD || path.join(root, 'build/viewer'));
const sessions = new Map();
const pending = new Map();
let profile, server, browser, origin, id = 0;

// The packaged page, Leaflet and event validation all run unmodified. Only the
// transport, visibility clock and first retry timer are controlled.
function stubBrowser(events) {
  let hidden = false;
  let clockOffset = 0;
  let renewOnEvent;
  let challenges = 0;
  const sockets = [];
  const retries = new Map();
  const terminalTimers = new Map();
  let holdTerminal = false;
  const setTimer = window.setTimeout.bind(window);
  const clearTimer = window.clearTimeout.bind(window);
  let retryClockEnabled = false;
  let nextRetryId = 0;
  window.setTimeout = (callback, delay, ...args) => {
    if (holdTerminal && delay === 6000) {
      const id = --nextRetryId;
      terminalTimers.set(id, () => callback(...args));
      return id;
    }
    if (!retryClockEnabled || delay !== 1000) return setTimer(callback, delay, ...args);
    const id = --nextRetryId;
    retries.set(id, () => callback(...args));
    return id;
  };
  window.clearTimeout = id => {
    if (!retries.delete(id) && !terminalTimers.delete(id)) clearTimer(id);
  };
  const monotonic = performance.now.bind(performance);
  performance.now = () => monotonic() + clockOffset;
  Object.defineProperty(document, 'hidden', { get: () => hidden });
  function visibility(next, delay = 0) {
    clockOffset += delay;
    hidden = next;
    document.dispatchEvent(new Event('visibilitychange'));
  }
  const parse = JSON.parse;
  JSON.parse = function (...args) {
    const result = parse.apply(this, args);
    if (Array.isArray(result) && result[0] === 'AUTH') challenges++;
    if (renewOnEvent && Array.isArray(result) && result[0] === 'EVENT' &&
        result[2]?.id === renewOnEvent) {
      // This parse occurs after viewer admission and before decrypt completes.
      renewOnEvent = undefined;
      visibility(false, 16000);
    }
    return result;
  };
  window.WebSocket = class extends EventTarget {
    static CONNECTING = 0;
    static OPEN = 1;
    static CLOSED = 3;
    readyState = 0;
    protocol = '';
    requests = 0;
    commands = [];
    constructor() {
      super();
      sockets.push(this);
      setTimeout(() => {
        if (this.readyState !== 0) return;
        this.readyState = 1;
        this.dispatchEvent(new Event('open'));
      }, 0);
    }
    send(raw) {
      const [command, subscription, filter] = parse(raw);
      this.commands.push(command);
      if (command === 'REQ') {
        this.requests++;
        this.subscription = subscription;
        this.author = filter.authors[0];
      }
    }
    close() {
      this.readyState = 3;
      this.dispatchEvent(new CloseEvent('close', { code: 1000, wasClean: true }));
    }
    deliver(index) {
      this.receive(['EVENT', this.subscription, events[index]]);
    }
    receiveBinary() {
      const data = new Uint8Array(24 * 1024).fill(255).buffer;
      this.dispatchEvent(new MessageEvent('message', { data }));
    }
    receive(message) {
      const data = JSON.stringify(message);
      this.dispatchEvent(new MessageEvent('message', { data }));
    }
  };
  window.fixture = {
    sockets, visibility, retries, terminalTimers, beforeUnload: 0,
    holdTerminal() { holdTerminal = true; },
    finishTerminal() {
      const callbacks = [...terminalTimers.values()];
      terminalTimers.clear();
      callbacks.forEach(callback => callback());
    },
    get challenges() { return challenges; },
    holdRetries() { retryClockEnabled = true; },
    disconnect() {
      retryClockEnabled = true;
      sockets.at(-1).close();
    },
    fireRetries() {
      const callbacks = [...retries.values()];
      retries.clear();
      for (const callback of callbacks) callback();
    },
    renewWhileValidating(index) {
      visibility(true);
      renewOnEvent = events[index].id;
      sockets.at(-1).deliver(index);
    },
  };
  addEventListener('beforeunload', () => fixture.beforeUnload++);
}

function send(method, params = {}, sessionId, timeout = 5000) {
  return new Promise((resolve, reject) => {
    const callId = ++id;
    const timer = setTimeout(() => {
      pending.delete(callId);
      reject(Error(`${method} timed out`));
    }, timeout);
    pending.set(callId, {
      method,
      resolve: result => { clearTimeout(timer); resolve(result); },
      reject: error => { clearTimeout(timer); reject(error); },
    });
    browser.stdio[3].write(JSON.stringify({ id: callId, method, params, sessionId }) + '\0');
  });
}

before(async () => {
  profile = mkdtempSync(path.join(tmpdir(), 'furtive-viewer-'));
  server = spawn('dart', ['run', 'apps/viewer/test/viewer_browser_fixture.dart', assets], {
    cwd: root, stdio: ['ignore', 'pipe', 'ignore'],
  });
  const lines = createInterface({ input: server.stdout });
  const [line] = await Promise.race([
    once(lines, 'line'), once(server, 'exit').then(() => []),
  ]);
  lines.close();
  assert.ok(/^http:\/\/127\.0\.0\.1:\d+$/.test(line ?? ''), 'fixture failed to start');
  origin = line;
  browser = spawn(process.env.CHROME_BIN || 'google-chrome', [
    '--headless', '--remote-debugging-pipe', '--disable-background-networking',
    '--no-first-run', `--user-data-dir=${profile}`, 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] });
  browser.on('exit', () => {
    for (const request of pending.values()) request.reject(Error('Chrome exited'));
  });
  let buffer = '';
  browser.stdio[4].setEncoding('utf8').on('data', chunk => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\0')) !== -1) {
      const message = JSON.parse(buffer.slice(0, end));
      buffer = buffer.slice(end + 1);
      if (message.id) {
        const request = pending.get(message.id);
        pending.delete(message.id);
        if (message.error) request?.reject(Error(`${request.method}: ${message.error.code}`));
        else request?.resolve(message.result);
      } else {
        sessions.get(message.sessionId)?.(message.method, message.params);
      }
    }
  });
  // The first Chrome launch on a fresh CI runner can take well over 5 seconds.
  await send('Browser.getVersion', {}, undefined, 45000);
}, { timeout: 60000 });

after(async () => {
  for (const child of [browser, server]) {
    if (child && child.exitCode === null && child.signalCode === null) {
      const exited = once(child, 'exit');
      child.kill();
      await exited;
    }
  }
  if (profile) rmSync(profile, { recursive: true, force: true });
});

async function until(check, message, timeout = 5000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(40);
  }
  assert.fail(message);
}

async function open(t, { initialPosition = true, backup = false, paused = false } = {}) {
  const { href, events } = await (await fetch(`${origin}/fixture${backup ? '?backup' : paused ? '?paused' : ''}`)).json();
  const { browserContextId } = await send('Target.createBrowserContext');
  const { targetId } = await send('Target.createTarget', { url: 'about:blank', browserContextId });
  const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
  t.after(async () => {
    sessions.delete(sessionId);
    await send('Target.disposeBrowserContext', { browserContextId });
  });
  const requested = [];
  sessions.set(sessionId, (event, params) => {
    if (event === 'Page.frameRequestedNavigation' && params.url.startsWith('geo:')) {
      requested.push(params.url);
    }
  });
  const c = (method, params) => send(method, params, sessionId);
  const evaluate = async expression => {
    const result = await c('Runtime.evaluate', { expression, returnByValue: true });
    assert.ok(!result.exceptionDetails, 'fixture page evaluation failed');
    return result.result.value;
  };
  const resize = (width, height) => c('Emulation.setDeviceMetricsOverride',
    { width, height, deviceScaleFactor: 1, mobile: true });
  const touch = (type, x, y) => c('Input.dispatchTouchEvent',
    { type, touchPoints: type === 'touchEnd' ? [] : [{ x, y }] });
  await c('Page.enable');
  if (process.env.VIEWER_TEST_CPU_RATE) {
    await c('Emulation.setCPUThrottlingRate', { rate: Number(process.env.VIEWER_TEST_CPU_RATE) });
  }
  await resize(360, 640);
  await c('Emulation.setTouchEmulationEnabled', { enabled: true });
  await c('Emulation.setUserAgentOverride', {
    userAgent: 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/140.0.0.0 Mobile Safari/537.36',
  });
  await c('Emulation.setEmulatedMedia', {
    features: [{ name: 'prefers-reduced-motion', value: 'reduce' }],
  });
  await c('Page.addScriptToEvaluateOnNewDocument', {
    source: `(${stubBrowser})(${JSON.stringify(events)})`,
  });
  await c('Page.navigate', { url: href });
  await until(() => evaluate('window.fixture?.sockets[0]?.requests === 1'), 'initial subscription');
  await evaluate(`(() => {
    const create = L.map;
    L.map = (...args) => (fixture.map = create(...args));
  })()`);
  const fix = index => `51.${505950 + index * 100},-0.165430`;
  const uri = index => `geo:${fix(index)}?q=${fix(index)}(Furtive)`;
  const matches = index => evaluate(`(() => {
    const a = document.querySelector('#directions');
    const marker = Object.values(fixture.map?._layers ?? {}).find(l => l instanceof L.Marker);
    const point = marker?.getLatLng();
    return !a.hidden && a.getAttribute('href') === ${JSON.stringify(uri(index))} &&
      [point?.lat.toFixed(6), point?.lng.toFixed(6)].join(',') === ${JSON.stringify(fix(index))};
  })()`);
  if (initialPosition) {
    await evaluate('fixture.sockets[0].deliver(0)');
    await until(() => matches(0), 'initial marker and destination');
  }
  return { c, evaluate, matches, resize, touch, requested, uri };
}

test('binary relay frames do not consume the viewer text-frame budget', { timeout: 15000 }, async t => {
  const { evaluate, matches } = await open(t, { initialPosition: false });
  await evaluate(`(() => {
    const socket = fixture.sockets[0];
    socket.receiveBinary();
    socket.deliver(0);
  })()`);
  await until(() => evaluate(
    "document.querySelector('#relays').textContent !== '0/1 relays'",
  ), 'viewer handled a frame');
  assert.equal(await evaluate("document.querySelector('#relays').textContent"), '1/1 relays');
  await until(() => matches(0), 'text position follows the ignored binary frame');
});

async function challengeRelay(evaluate) {
  await evaluate(`fixture.sockets[0].receive(['AUTH', 'fixture-challenge'])`);
  await until(() => evaluate('fixture.challenges === 1'), 'AUTH challenge received');
  assert.equal(await evaluate("document.querySelector('#relays').textContent"), '0/1 relays');
  assert.equal(await evaluate('fixture.sockets[0].readyState'), 1);
  assert.deepEqual(await evaluate('fixture.sockets[0].commands'), ['REQ']);
}

test('a viewer accepts service after AUTH, without counting the challenge as service', { timeout: 15000 }, async t => {
  const { evaluate, matches } = await open(t, { initialPosition: false });
  await challengeRelay(evaluate);
  await evaluate(`fixture.sockets[0].receive(['EOSE', fixture.sockets[0].subscription])`);
  await until(() => evaluate("document.querySelector('#relays').textContent === '1/1 relays'"), 'EOSE confirms anonymous service');
  await evaluate('fixture.sockets[0].deliver(0)');
  await until(() => matches(0), 'challenged relay delivers a position');
  assert.deepEqual(await evaluate('fixture.sockets.map(socket => socket.commands)'), [['REQ']]);
});

for (const reason of ['auth-required', 'restricted']) {
  test(`a viewer rejects a challenged relay only on a real ${reason} refusal`, { timeout: 15000 }, async t => {
    const { evaluate } = await open(t, { initialPosition: false });
    await challengeRelay(evaluate);
    await evaluate(`(() => {
      fixture.holdRetries();
      fixture.sockets[0].receive(['CLOSED', fixture.sockets[0].subscription, ${JSON.stringify(`${reason}: fixture`)}]);
    })()`);
    await until(() => evaluate("document.querySelector('#relays').textContent === '0/1 relays · 1 rejected'"), 'CLOSED rejects the relay');
    await evaluate(`(() => {
      fixture.visibility(true);
      fixture.visibility(false, 16000);
      fixture.fireRetries();
    })()`);
    assert.equal(await evaluate('fixture.retries.size'), 0);
    assert.equal(await evaluate('fixture.sockets[0].readyState'), 3);
    assert.deepEqual(await evaluate('fixture.sockets.map(socket => socket.commands)'), [['REQ']]);
  });
}

test('directions follows the sorted marker, survives geo tap and respects manual pan', { timeout: 20000 }, async t => {
  const { evaluate, matches, resize, touch, requested, uri } = await open(t);
  await evaluate('fixture.sockets[0].deliver(2)');
  await until(() => matches(2), 'new marker and destination');
  await evaluate('fixture.sockets[0].deliver(1)');
  // Wait for the older point to reach the polyline, not just the socket.
  await until(() => evaluate(`Object.values(fixture.map._layers).some(
    l => l instanceof L.Polyline && l.getLatLngs().length === 3)`), 'older point accepted into the trace');
  assert.ok(await matches(2), 'out-of-order point must not replace the marker or destination');
  await touch('touchStart', 95, 385);
  await touch('touchMove', 128, 410);
  await touch('touchMove', 165, 441);
  await touch('touchEnd', 165, 441);
  await until(() => evaluate("document.querySelector('#follow-toggle').getAttribute('aria-pressed') === 'false'"), 'manual drag turns off Following');
  await evaluate('fixture.pannedCenter = fixture.map.getCenter(); true');
  await resize(673, 224);
  await until(() => evaluate(`(() => {
    const { x, y } = fixture.map.getSize();
    return x === 401 && y === 224;
  })()`), 'Leaflet uses short landscape dimensions');
  const actions = await evaluate(`Array.from(document.querySelectorAll('#map-actions .action'), e => {
    const b = e.getBoundingClientRect();
    return [b.x, b.y, b.right, b.bottom, b.height];
  })`);
  assert.ok(actions.every(([x, y, right, bottom, h]) => x === actions[0][0] &&
    y >= 0 && right <= 673 && bottom <= 224 && h >= 48));
  assert.ok(actions[0][3] <= actions[1][1] && actions[1][3] <= actions[2][1]);
  await evaluate('fixture.sockets[0].deliver(4)');
  await until(() => matches(4), 'new fix after panning');
  assert.ok(await evaluate('fixture.map.distance(fixture.pannedCenter, fixture.map.getCenter()) < 4'));
  const [x, y] = await evaluate(`(() => {
    const r = document.querySelector('#directions').getBoundingClientRect();
    return [r.x + r.width / 2, r.y + r.height / 2];
  })()`);
  await touch('touchStart', x, y);
  await touch('touchEnd', x, y);
  await until(() => requested.includes(uri(4)), 'native geo navigation attempt');
  await until(() => evaluate('fixture.beforeUnload > 0'), 'geo tap should exercise beforeunload');
  await evaluate('fixture.sockets[0].deliver(5)');
  await until(() => matches(5), 'position after geo tap');
  await evaluate(`dispatchEvent(new PageTransitionEvent('pagehide', { persisted: false })); true`);
  await until(() => evaluate('fixture.sockets[0].readyState === 3'), 'real pagehide cleans up the session');
});

test('renewal preserves an admitted ephemeral update and ignores the old socket', { timeout: 15000 }, async t => {
  const { evaluate, matches } = await open(t);
  await evaluate('fixture.renewWhileValidating(1)');
  await until(() => evaluate('fixture.sockets[1]?.requests === 1'), 'one replacement subscription');
  await until(() => matches(1), 'admitted live update was lost without replay');
  await evaluate(`(() => {
    fixture.sockets[0].deliver(3);
    fixture.sockets[1].deliver(2);
    fixture.visibility(true);
    fixture.visibility(false);
  })()`);
  await until(() => matches(2), 'superseded socket frame must not replace the new marker');
  assert.deepEqual(await evaluate('fixture.sockets.map(s => s.requests)'), [1, 1]);
});

test('an admitted terminal update survives renewal and prevents a later refresh', { timeout: 15000 }, async t => {
  const { evaluate, matches } = await open(t);
  await evaluate('fixture.renewWhileValidating(6)');
  await until(() => evaluate('fixture.sockets[1]?.requests === 1'), 'one replacement subscription before end');
  await until(() => matches(6), 'Directions still targets the final point');
  assert.equal(await evaluate("document.querySelector('#freshness').textContent"), 'ENDED');
  await evaluate(`(() => {
    fixture.visibility(true);
    fixture.visibility(false, 16000);
  })()`);
  assert.deepEqual(await evaluate('fixture.sockets.map(s => s.requests)'), [1, 1]);
  assert.ok(await matches(6), 'a later foreground leaves the final destination intact');
});

test('changing the share fragment clears the track and subscribes to the new share', { timeout: 15000 }, async t => {
  const { evaluate } = await open(t);
  const author = await evaluate('fixture.sockets[0].author');
  const { href } = await (await fetch(`${origin}/fixture`)).json();
  await evaluate(`window.location.hash = ${JSON.stringify(new URL(href).hash)}; true`);
  await until(() => evaluate(
    `Boolean(window.fixture?.sockets[0]?.author && window.fixture.sockets[0].author !== ${JSON.stringify(author)})`,
  ).catch(() => false), 'the new share has a different subscription');
  assert.equal(await evaluate("document.querySelector('#directions').hidden"), true);
});

test('terminal grace admits a late final snapshot, then closes sockets and pending retries', { timeout: 15000 }, async t => {
  const { evaluate, matches } = await open(t, { backup: true });
  await until(() => evaluate('fixture.sockets[1]?.requests === 1'), 'backup subscribed');
  await evaluate(`(() => {
    fixture.holdTerminal();
    fixture.disconnect();
    fixture.sockets[0].deliver(6);
  })()`);
  await until(() => matches(6), 'final live event');
  assert.equal(await evaluate("document.querySelector('#freshness').textContent"), 'ENDED');
  assert.equal(await evaluate('fixture.sockets[0].readyState'), 1);
  await evaluate('fixture.sockets[0].deliver(7)');
  await until(() => evaluate(`Object.values(fixture.map._layers).some(
    layer => layer instanceof L.Polyline && layer.getLatLngs().length === 3
  )`), 'late snapshot restores the missing point');
  assert.equal(await evaluate('fixture.retries.size'), 1, 'backup has a retry in flight');
  assert.equal(await evaluate('fixture.terminalTimers.size'), 1, 'terminal grace was scheduled');
  await evaluate('fixture.finishTerminal()');
  await until(() => evaluate('fixture.sockets[0].readyState === 3'), 'relay closed after grace');
  assert.equal(await evaluate('fixture.retries.size'), 0, 'pending retry canceled');
  await evaluate('fixture.fireRetries()');
  assert.deepEqual(await evaluate('fixture.sockets.map(s => s.requests)'), [1, 1]);
  assert.ok(await matches(6), 'the final destination remains available');
});

test('a late viewer sees the frozen position and PAUSED from the snapshot', { timeout: 15000 }, async t => {
  const { evaluate, matches } = await open(t, { initialPosition: false, paused: true });
  await evaluate('fixture.sockets[0].deliver(7)');
  await until(() => matches(0), 'fresh paused heartbeat bootstraps the frozen marker and destination');
  assert.equal(await evaluate("document.querySelector('#freshness').textContent"), 'PAUSED');
});

test('foreground does not interrupt retry backoff after disconnection', { timeout: 15000 }, async t => {
  const { evaluate } = await open(t);
  await evaluate('fixture.disconnect()');
  await until(() => evaluate('fixture.retries.size === 1'), 'disconnection scheduled a retry');
  const count = await evaluate(`(() => {
    fixture.visibility(true);
    fixture.visibility(false, 16000);
    return fixture.sockets.length;
  })()`);
  assert.equal(count, 1, 'visibility bypassed the pending backoff');
  assert.equal(await evaluate('fixture.retries.size'), 1, 'foreground canceled the scheduled retry');
  await evaluate('fixture.fireRetries()');
  await until(() => evaluate('fixture.sockets[1]?.requests === 1'), 'pending retry was not preserved');
  assert.deepEqual(await evaluate('fixture.sockets.map(s => s.requests)'), [1, 1]);
});

// Safe-area emulation is an experimental CDP method; run this separately from
// mandatory CI coverage, which must work with the runner's installed Chrome.
if (process.env.VIEWER_TEST_SAFE_AREA === '1') {
  test('short landscape applies only the outer safe-area insets', { timeout: 15000 }, async t => {
    const { c, evaluate, resize } = await open(t);
    await c('Emulation.setSafeAreaInsetsOverride', {
      insets: { left: 36, right: 44, top: 0, bottom: 0 },
    });
    const geometry = () => evaluate(`(() => {
      const style = selector => getComputedStyle(document.querySelector(selector));
      const telemetry = style('.telemetry');
      return {
        telemetryLeft: telemetry.paddingLeft, telemetryRight: telemetry.paddingRight,
        zoom: style('.leaflet-top.leaflet-left').marginLeft,
        attribution: style('.leaflet-bottom.leaflet-left').marginLeft,
        notices: parseFloat(style('.map-notices').left),
        actions: style('#map-actions').right,
      };
    })()`);
    const portrait = await geometry();
    assert.equal(portrait.telemetryRight, '44px');
    assert.equal(portrait.zoom, '36px');
    await resize(673, 224);
    const short = await geometry();
    assert.deepEqual(
      [short.telemetryLeft, short.telemetryRight, short.zoom, short.attribution, short.actions],
      ['36px', '14px', '0px', '0px', '44px'],
    );
    assert.ok(Math.abs(short.notices - 49.6) < 0.1);
  });
}
