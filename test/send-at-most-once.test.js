#!/usr/bin/env node
/*
 * The chat send must deliver a prompt AT MOST ONCE.
 *
 * The flyout runs its streaming turn through `curl` (QML's XMLHttpRequest
 * buffers the whole response, so SSE can't render token-by-token through it).
 * That put the retry policy in curl's hands, and `--retry` does NOT mean "retry
 * only before delivery" — per `man curl` its "transient" set includes HTTP 408,
 * 429, 500, 502, 503 and 504, every one of which the bridge can only answer
 * with AFTER it has accepted the POST. So a 503 made curl re-send the prompt,
 * and the agent (which has shell and filesystem tools) ran the turn again.
 *
 * The fix splits a send in two: the retry budget goes on a cheap idempotent
 * `GET /v1/models`, and the POST that carries the prompt gets no retry flags.
 *
 * The argv builders below are mirrors of Bridge.qml `pumpQueue()` /
 * `startChatPost()` (they are ~10 lines each). Two guards keep the copies
 * honest against the file the panel actually runs: `Bridge.qml itself ...`
 * re-asserts the two properties on the real QML, so a revert there can't pass
 * with stale mirrors, and `the argv mirrors still match Bridge.qml` at the foot
 * fails if the copies drift at all. The live cases then actually run curl
 * against a stand-in bridge and count deliveries, because the delivery count is
 * the whole point of the change.
 *
 *   node --test test/
 */
'use strict';

const test = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const { execFile } = require('node:child_process');

// --- mirrors of Bridge.qml --------------------------------------------------
function preflightCommand(base) {
  return ['curl', '-s', '-o', '/dev/null', '-f',
    '--retry', '5', '--retry-connrefused', '--retry-delay', '2',
    '--max-time', '30',
    base + '/v1/models'];
}

function chatPostCommand(base, payload) {
  return ['curl', '-N', '-s', '-f', '-X', 'POST',
    base + '/v1/chat/completions',
    '-H', 'Content-Type: application/json',
    '-d', payload];
}

// --- helpers ----------------------------------------------------------------
const run = argv => new Promise(resolve => {
  execFile(argv[0], argv.slice(1), { timeout: 60000 }, (err, stdout) => {
    resolve({ code: err ? (typeof err.code === 'number' ? err.code : 1) : 0, stdout });
  });
});

// A port that was free a moment ago. The restart case has to know the URL
// before anything is listening on it, so port 0 can't be used directly.
const freePort = () => new Promise(resolve => {
  const s = http.createServer();
  s.listen(0, '127.0.0.1', () => {
    const { port } = s.address();
    s.close(() => resolve(port));
  });
});

/*
 * Stand-in bridge. `status` is what POST /v1/chat/completions answers with;
 * 200 streams two SSE deltas and [DONE]. Every POST body is recorded, so
 * `deliveries` is the number of times the prompt actually reached the server.
 */
function bridge({ status = 200 } = {}) {
  const deliveries = [];
  const srv = http.createServer((req, res) => {
    const path = req.url.split('?')[0];
    if (req.method === 'GET' && path.startsWith('/v1/models')) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify({ object: 'list', data: [{ id: 'openclaw' }] }));
    }
    if (req.method === 'POST' && path.startsWith('/v1/chat/completions')) {
      let body = '';
      req.on('data', c => body += c);
      req.on('end', () => {
        deliveries.push(body);
        if (status !== 200) {
          res.writeHead(status, { 'Content-Type': 'text/plain' });
          return res.end('bridge busy\n');
        }
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        res.write('data: {"choices":[{"delta":{"content":"Hel"}}]}\n\n');
        setTimeout(() => {
          res.write('data: {"choices":[{"delta":{"content":"lo"}}]}\n\n');
          res.write('data: [DONE]\n\n');
          res.end();
        }, 50);
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });
  return {
    deliveries,
    listen: port => new Promise(r => srv.listen(port, '127.0.0.1', r)),
    close: () => new Promise(r => srv.close(r)),
  };
}

const PAYLOAD = JSON.stringify({
  model: 'openclaw',
  session: 'agent:main:flyout-test',
  messages: [{ role: 'user', content: 'delete the old exports' }],
  stream: true,
});

// --- argv shape -------------------------------------------------------------
// Cheap guard that states the intent, so a future edit that "helpfully" puts a
// retry back on the POST fails here with the reason attached.
test('the POST that carries the prompt has no retry flag', () => {
  const argv = chatPostCommand('http://127.0.0.1:8787', PAYLOAD);
  const retryFlags = argv.filter(a => a.startsWith('--retry'));
  assert.deepStrictEqual(retryFlags, [],
    'a --retry* flag on this request re-sends the prompt and runs the turn twice');
  assert.ok(argv.includes('-f'),
    '-f/--fail so an HTTP error is an error, not a silent empty stream');
});

test('the preflight probe keeps the retry budget, and is idempotent', () => {
  const argv = preflightCommand('http://127.0.0.1:8787');
  assert.ok(argv.includes('--retry'), 'the bridge-restart tolerance lives here now');
  assert.ok(argv.includes('--retry-connrefused'));
  assert.ok(argv.includes('--max-time'), 'a hung bridge must error, not wedge the queue');
  assert.ok(argv.at(-1).endsWith('/v1/models'),
    'must be a side-effect-free GET — every retry of it is a re-send');
  assert.ok(!argv.includes('-d') && !argv.includes('-X'),
    'the probe must not carry a body or start a turn');
});

// --- the same two properties, read off the file the panel actually runs -----
// The builders above are hand-copies, so on their own they stay green through a
// revert of the QML — the drift the header asks us to avoid would pass CI.
// This re-asserts against the QML itself, so the guard bites on the real file.
// Since the component split, the send path lives in Bridge.qml, not shell.qml.
const QML = fs.readFileSync(
  path.join(__dirname, '..', 'quickshell', 'openclaw-sidebar', 'Bridge.qml'), 'utf8');

// `<id>.command = [ ... ];` -> the quoted tokens in it. Computed elements
// (bridge.base, payload) aren't literals, so the URL path is what survives.
function commandTokens(id) {
  const m = QML.match(new RegExp(id + '\\.command\\s*=\\s*\\[([\\s\\S]*?)\\];'));
  assert.ok(m, `${id}.command = [...] not found in Bridge.qml`);
  return [...m[1].matchAll(/"([^"]*)"/g)].map(x => x[1]);
}

test('Bridge.qml itself keeps the retry budget off the prompt POST', () => {
  const probe = commandTokens('preflightProc');
  assert.ok(probe.includes('/v1/models'), 'the probe must stay the side-effect-free GET');
  assert.ok(probe.includes('--retry') && probe.includes('--retry-connrefused'),
    'the bridge-restart tolerance must stay on the probe');

  const post = commandTokens('chatProc');
  assert.ok(post.includes('/v1/chat/completions'), 'matched the wrong block');
  assert.deepStrictEqual(post.filter(a => a.startsWith('--retry')), [],
    'a --retry* flag here re-sends the prompt and runs the turn again');
  assert.ok(post.includes('-f'),
    '-f/--fail so an HTTP error is an error, not a silent empty stream');
});

// --- the regression: a 5xx must not re-run the turn -------------------------
test('a bridge that 503s the turn gets exactly one delivery', async () => {
  const port = await freePort();
  const b = bridge({ status: 503 });
  await b.listen(port);
  const base = `http://127.0.0.1:${port}`;
  try {
    const pre = await run(preflightCommand(base));
    assert.strictEqual(pre.code, 0, 'the probe answers 200 even while turns are refused');

    const post = await run(chatPostCommand(base, PAYLOAD));
    assert.strictEqual(b.deliveries.length, 1,
      `prompt delivered ${b.deliveries.length}x on a 503 — each one runs the turn again`);
    assert.strictEqual(post.code, 22, '-f surfaces the 503 as a failure, not "(no reply)"');
  } finally {
    await b.close();
  }
});

// --- and the behaviour 6a606f1 was added for must still work ----------------
test('a bridge that is down at send time and comes up is waited out, once', async () => {
  const port = await freePort();
  const base = `http://127.0.0.1:${port}`;
  const b = bridge();
  // Nothing is listening yet: the probe must ride this out rather than fail.
  const comingUp = new Promise(r => setTimeout(() => b.listen(port).then(r), 3000));
  try {
    const pre = await run(preflightCommand(base));
    await comingUp;
    assert.strictEqual(pre.code, 0,
      'the probe must survive a bridge that is restarting (--retry-connrefused)');

    const post = await run(chatPostCommand(base, PAYLOAD));
    assert.strictEqual(post.code, 0, 'curl exits clean with the stream intact');
    assert.strictEqual(b.deliveries.length, 1, 'and the prompt went out exactly once');
    assert.strictEqual(JSON.parse(b.deliveries[0]).messages[0].content,
      'delete the old exports');
    // The deltas still arrive unbuffered and parseable, i.e. -N still streams.
    assert.match(post.stdout, /"content":"Hel"/);
    assert.match(post.stdout, /\[DONE\]/);
  } finally {
    await b.close();
  }
});

/*
 * The mirrors above are only evidence as long as they still describe Bridge.qml.
 * Pull the two argv literals out of the real file and compare them flag for
 * flag. The one that matters most is the negative: if a future edit puts any
 * `--retry*` back on the POST, the at-most-once property is gone and no live
 * case above would notice, because they exercise the mirrors, not the panel.
 */
test('the argv mirrors still match Bridge.qml', () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const qml = fs.readFileSync(
    path.join(__dirname, '..', 'quickshell', 'openclaw-sidebar', 'Bridge.qml'),
    'utf8'
  );

  // `x.command = [ ... ];` -> the quoted string literals, in order. The two
  // commands are built from string literals plus `bridge.base + "/path"`, so
  // reading the literals out is enough to compare the flags.
  const argvOf = (assignee, source) => {
    const m = source.match(new RegExp(assignee + '\\.command = \\[([\\s\\S]*?)\\];'));
    assert.ok(m, `could not find ${assignee}.command in Bridge.qml`);
    return (m[1].match(/"[^"]*"/g) || []).map(s => s.slice(1, -1));
  };

  const BASE = 'http://127.0.0.1:8787';
  const literals = cmd => cmd.map(a => a.startsWith(BASE) ? a.slice(BASE.length) : a);

  assert.deepStrictEqual(argvOf('preflightProc', qml), literals(preflightCommand(BASE)),
    'preflightProc.command in Bridge.qml has drifted from preflightCommand() here');

  const post = argvOf('chatProc', qml);
  assert.deepStrictEqual(post, literals(chatPostCommand(BASE, '')).filter(a => a !== ''),
    'chatProc.command in Bridge.qml has drifted from chatPostCommand() here');
  assert.ok(!post.some(a => a.startsWith('--retry')),
    'a --retry flag is back on the POST that carries the prompt: the turn can run twice again');
});
