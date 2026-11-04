#!/usr/bin/env node
/*
 * A session switch must not leave the previous chat on screen, and a turn still
 * streaming on the chat you left must not write into the one you opened.
 *
 * Both halves of quickshell/openclaw-sidebar/Bridge.qml:
 *
 *   switchSession()/newChat()  clear the model and detach curIdx
 *   the three chatModelInner.set() call sites  write only through rowLive()
 *
 * reconcileHistory() already rebuilds a diverged window, so a switch is no
 * longer the silent no-op it was before the component split — but it rebuilds
 * only once /history answers, and the busy guard would hold the old transcript
 * there for the whole of an in-flight turn. Clearing up front is what makes the
 * switch immediate; detaching curIdx is what stops the old turn following you.
 *
 * rowLive() is pure, so it is lifted out of the QML and run for real (same
 * trick as reconcile.test.js). The call sites and the clear/detach are
 * structural, so they are asserted against the source — QML has no test runner
 * and these are one-line edits that a revert would otherwise pass.
 *
 *   node --test test/
 */
'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const QML_PATH = path.join(__dirname, '..', 'quickshell', 'openclaw-sidebar', 'Bridge.qml');
const QML = fs.readFileSync(QML_PATH, 'utf8');

// Find `function <name>(...) {` and brace-match to its end. Throws loudly
// rather than silently testing nothing if the function is gone or renamed.
function qmlFunction(name) {
  const m = QML.match(new RegExp('function\\s+' + name + '\\s*\\(([^)]*)\\)\\s*\\{'));
  assert.ok(m, `function ${name}(...) not found in Bridge.qml`);
  const open = m.index + m[0].length - 1;
  let depth = 0, end = -1;
  for (let i = open; i < QML.length; i++) {
    if (QML[i] === '{') depth++;
    else if (QML[i] === '}' && --depth === 0) { end = i; break; }
  }
  assert.notEqual(end, -1, `could not brace-match ${name} in Bridge.qml`);
  return { args: m[1].trim(), body: QML.slice(open + 1, end) };
}

// --- rowLive(), lifted and run ---------------------------------------------
const rowLiveSrc = qmlFunction('rowLive');
const rowLive = (() => {
  assert.ok(rowLiveSrc.body.includes('chatModelInner'),
    'rowLive no longer consults chatModelInner');
  const f = new Function('chatModelInner', rowLiveSrc.args,
    rowLiveSrc.body.replace(/\bchatModelInner\b/g, 'chatModelInner'));
  return (count, i) => f({ count }, i);
})();

test('rowLive rejects a detached streaming row', () => {
  // switchSession/newChat set curIdx to -1 precisely so the stream stops writing.
  assert.equal(rowLive(10, -1), false);
});

test('rowLive rejects a row the model has shrunk past', () => {
  // A clear, or reconcileHistory rebuilding on a diverged window, can leave
  // curIdx pointing past the end. ListModel.set() there is not a no-op.
  assert.equal(rowLive(3, 3), false);
  assert.equal(rowLive(3, 7), false);
  assert.equal(rowLive(0, 0), false);
});

test('rowLive accepts a row that is still on screen', () => {
  assert.equal(rowLive(3, 0), true);
  assert.equal(rowLive(3, 2), true);
});

// --- the structural half ----------------------------------------------------
test('switchSession clears the transcript and detaches the streaming row', () => {
  const body = qmlFunction('switchSession').body;
  assert.match(body, /chatModelInner\.clear\(\)/,
    'without the clear, the chat you left stays on screen until /history answers — ' +
    'and for the whole of an in-flight turn, because of the busy guard');
  assert.match(body, /curIdx\s*=\s*-1/,
    'without detaching curIdx, a turn streaming on the old session writes into the new transcript');
});

test('newChat clears the transcript and detaches the streaming row', () => {
  const body = qmlFunction('newChat').body;
  assert.match(body, /chatModelInner\.clear\(\)/, 'New chat must blank the panel');
  assert.match(body, /curIdx\s*=\s*-1/,
    'without detaching curIdx, the previous turn streams into the new chat');
});

test('every chatModelInner.set() on the streaming row goes through rowLive', () => {
  // The stream delta, the "(no reply)"/unreachable fallback, and the preflight
  // failure text all target curIdx. A bare `curIdx >= 0` is not enough: the row
  // can also have been shrunk away.
  const sets = [...QML.matchAll(/chatModelInner\.set\(\s*bridge\.curIdx\b/g)];
  assert.ok(sets.length >= 3,
    `expected the three curIdx set() call sites, found ${sets.length}`);
  for (const m of sets) {
    // Look back over the guard that precedes this call.
    const before = QML.slice(Math.max(0, m.index - 400), m.index);
    const guard = before.slice(before.lastIndexOf('if ('));
    assert.match(guard, /rowLive\(\s*bridge\.curIdx\s*\)/,
      'a curIdx set() reached without rowLive(): it can write into another ' +
      "session's transcript, or past the end of this one");
  }
});

test('the history busy guard exempts an empty model', () => {
  // switchSession clears first, so without the exemption a switch made mid-turn
  // sat on a blank panel until the turn finished.
  const body = qmlFunction('loadHistory').body;
  assert.match(body, /bridge\.busy\s*&&\s*!restoring\s*&&\s*chatModelInner\.count\s*>\s*0/,
    'the busy guard must not bail on an empty model — there is no optimistic ' +
    'state to protect, and a switch mid-turn would stare at a blank panel');
});
