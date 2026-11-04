#!/usr/bin/env node
/*
 * Unit tests for the bridge's pure functions.
 *
 *   make test        (or: node --test test/)
 *
 * Scope is deliberate: these five functions decide what the panel SHOWS and what
 * it can REACH, they are pure string-in/value-out, and they are the ones that have
 * actually gone wrong. `parseTranscript` decides whether your reply appears at
 * all; `isChatSession` decides whether a chat is clickable in the drawer — and an
 * unanchored regex in it meant a session called `latest-notes` was unreachable
 * with nothing to indicate why.
 *
 * Requiring the bridge does not start the server (see the require.main guard at
 * the bottom of bin/openclaw-ai-bridge.js), so there is nothing to mock, no port
 * to bind and no sqlite fixture to build.
 */
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');

const {
  cleanContent,
  isPureMachinery,
  lastUserMessage,
  parseTranscript,
  isChatSession,
  isInternalSessionKey,
} = require('../bin/openclaw-ai-bridge.js');

// A transcript row as the gateway writes it, so the tests read like the data does.
function msgEvent(role, content) {
  return JSON.stringify({ type: 'message', message: { role, content } });
}

test('cleanContent strips the working-directory banner and keeps the real text', () => {
  assert.equal(
    cleanContent('[Working directory: /home/jan/src/openclaw-flyout] fix the drawer'),
    'fix the drawer'
  );
  // leading whitespace before and after the banner
  assert.equal(cleanContent('  [Working directory: /tmp]\n\nhello'), 'hello');
  // only at the START — a banner quoted mid-message is the user's own text
  assert.equal(
    cleanContent('see [Working directory: /tmp] in the log'),
    'see [Working directory: /tmp] in the log'
  );
  // a message that is nothing but the banner cleans to empty (isPureMachinery then drops it)
  assert.equal(cleanContent('[Working directory: /tmp]'), '');
  // no banner: untouched, including internal whitespace
  assert.equal(cleanContent('plain  text'), 'plain  text');
  // non-strings must not throw — parseTranscript feeds this whatever JSON held
  assert.equal(cleanContent(null), '');
  assert.equal(cleanContent(undefined), '');
  assert.equal(cleanContent(0), '');
});

test('isPureMachinery drops harness rows and keeps human text', () => {
  // nothing to show
  assert.equal(isPureMachinery(''), true);
  assert.equal(isPureMachinery('   \n  '), true);
  assert.equal(isPureMachinery(null), true);
  // harness preambles
  assert.equal(isPureMachinery('Reply with only the token OK'), true);
  assert.equal(isPureMachinery('reply with exact text below'), true);
  assert.equal(isPureMachinery('Output only the token DONE'), true);
  assert.equal(isPureMachinery('NO_REPLY'), true);
  assert.equal(isPureMachinery('no_reply'), true);
  // leading/trailing whitespace must not save a machinery row
  assert.equal(isPureMachinery('  NO_REPLY  '), true);

  // real messages, including ones that merely MENTION the machinery
  assert.equal(isPureMachinery('why did it say NO_REPLY?'), false);
  assert.equal(isPureMachinery('Reply soon please'), false);
  assert.equal(isPureMachinery('no_reply_yet'), false);
  assert.equal(isPureMachinery('ok'), false);
});

test('lastUserMessage finds the last user turn, in either content shape', () => {
  assert.equal(
    lastUserMessage([
      { role: 'user', content: 'first' },
      { role: 'assistant', content: 'reply' },
      { role: 'user', content: 'second' },
    ]),
    'second'
  );
  // OpenAI multi-part content: parts are concatenated in order
  assert.equal(
    lastUserMessage([{ role: 'user', content: [{ type: 'text', text: 'a' }, { type: 'text', text: 'b' }] }]),
    'ab'
  );
  // mixed bare strings and parts, and parts with no text field
  assert.equal(
    lastUserMessage([{ role: 'user', content: ['a', { text: 'b' }, { type: 'image_url' }] }]),
    'ab'
  );
  // a trailing assistant/system turn must not hide the user's message
  assert.equal(
    lastUserMessage([
      { role: 'user', content: 'ask' },
      { role: 'assistant', content: 'answer' },
    ]),
    'ask'
  );
  // nothing to send
  assert.equal(lastUserMessage([]), '');
  assert.equal(lastUserMessage([{ role: 'assistant', content: 'hi' }]), '');
  assert.equal(lastUserMessage(null), '');
  assert.equal(lastUserMessage(undefined), '');
  assert.equal(lastUserMessage('not an array'), '');
  // a null entry in the array must not throw
  assert.equal(lastUserMessage([null, { role: 'user', content: 'x' }]), 'x');
});

test('parseTranscript returns display-ready user/assistant turns', () => {
  const raw = [
    msgEvent('user', '[Working directory: /tmp] hello'),
    msgEvent('assistant', 'hi there'),
  ].join('\n');
  assert.deepEqual(parseTranscript(raw), [
    { role: 'user', content: 'hello' },
    { role: 'assistant', content: 'hi there' },
  ]);
});

test('parseTranscript skips everything that is not a displayable message', () => {
  const raw = [
    '',                                                   // blank line
    '   ',                                                // whitespace line
    '{not json',                                          // unparseable: skip, do not throw
    JSON.stringify({ type: 'tool_use', message: { role: 'user', content: 'x' } }),   // wrong type
    JSON.stringify({ type: 'message' }),                  // no message body
    msgEvent('system', 'you are a helpful assistant'),    // non-displayable role
    msgEvent('tool', 'ran bash'),                         // non-displayable role
    msgEvent('user', 'NO_REPLY'),                         // pure machinery
    msgEvent('user', '[Working directory: /tmp]'),        // banner only -> empty -> machinery
    msgEvent('assistant', '   '),                         // whitespace only
    msgEvent('user', 'the only real turn'),
  ].join('\n');
  assert.deepEqual(parseTranscript(raw), [{ role: 'user', content: 'the only real turn' }]);
});

test('parseTranscript joins multi-part content and trims', () => {
  const raw = [
    JSON.stringify({ type: 'message', message: { role: 'assistant', content: [{ text: 'part1 ' }, { text: 'part2' }] } }),
    JSON.stringify({ type: 'message', message: { role: 'user', content: ['  spaced  '] } }),
    JSON.stringify({ type: 'message', message: { role: 'assistant', content: [{ no: 'text' }, 'tail'] } }),
  ].join('\n');
  assert.deepEqual(parseTranscript(raw), [
    { role: 'assistant', content: 'part1 part2' },
    { role: 'user', content: 'spaced' },
    { role: 'assistant', content: 'tail' },
  ]);
});

test('parseTranscript handles no input without throwing', () => {
  assert.deepEqual(parseTranscript(''), []);
  assert.deepEqual(parseTranscript(null), []);
  assert.deepEqual(parseTranscript(undefined), []);
  // transcriptRaw() returns '' on any sqlite failure, so this is the real error path
  assert.deepEqual(parseTranscript('\n\n\n'), []);
});

test('parseTranscript preserves order and duplicate turns', () => {
  const raw = [msgEvent('user', 'a'), msgEvent('user', 'a'), msgEvent('assistant', 'b')].join('\n');
  assert.deepEqual(parseTranscript(raw), [
    { role: 'user', content: 'a' },
    { role: 'user', content: 'a' },
    { role: 'assistant', content: 'b' },
  ]);
});

test('isInternalSessionKey rejects machine-generated keys only', () => {
  for (const key of [
    'agent:main:cron:nightly',
    'agent:main:run:1234',
    'agent:main:hook:post',
    'agent:main:node:worker',
    'agent:main:subagent:reviewer',
  ]) {
    assert.equal(isInternalSessionKey(key), true, `${key} should be internal`);
  }
  for (const key of [
    'agent:main:ai-flyout',
    'agent:main:latest-notes',
    'agent:main:flyout-1758000000000',
    'agent:main:flyout-test',
  ]) {
    assert.equal(isInternalSessionKey(key), false, `${key} should not be internal`);
  }
  // no key at all is not something to restore
  assert.equal(isInternalSessionKey(''), true);
  assert.equal(isInternalSessionKey(null), true);
  assert.equal(isInternalSessionKey(undefined), true);
});

test('isChatSession lists real conversations', () => {
  for (const key of [
    'agent:main:ai-flyout',
    'agent:main:mic-fixer',
    'agent:other:notes',
    'bare-key-with-no-agent-prefix',
    // "✚ New chat" mints `flyout-<ts>`. These were hidden while the chat turn was
    // pinned back to DEFAULT_SESSION, because the key then held nothing worth
    // clicking. The pin is gone: they are ordinary sessions with their own
    // history, and the drawer is the only way back to one. Empty ones still drop
    // out on the null-title filter, so listing them costs nothing.
    'agent:main:flyout-1758000000000',
  ]) {
    assert.equal(isChatSession(key), true, `${key} should be listed`);
  }
});

test('isChatSession hides internal and diagnostic sessions', () => {
  for (const key of [
    'agent:main:cron:nightly',      // internal
    'agent:main:subagent:reviewer', // internal (the QML copy used to miss this one)
    'agent:main:test',
    'agent:main:flyout-test',
    'agent:main:diag',
    'agent:main:flyout-diag',
    'agent:main:probe-1',
    'agent:main:selftest',
    'agent:main:healthprobe',
    'agent:main:flytest',
    'agent:main:empty',
    // `flyout-<ts>` itself is now listed (see the test above); a flyout- key that
    // ALSO reads as diagnostic still is not.
  ]) {
    assert.equal(isChatSession(key), false, `${key} should be hidden`);
  }
  assert.equal(isChatSession(''), false);
  assert.equal(isChatSession(null), false);
});

// This is the regression the whole file exists for.
test('isChatSession does not hide a real chat whose name merely contains a stop word', () => {
  for (const key of [
    'agent:main:latest-notes',     // contains "test"
    'agent:main:protest-draft',    // contains "test"
    'agent:main:greatest-hits',    // contains "test"
    'agent:main:diagnose-the-mic', // contains "diag"
    'agent:main:probes-of-mars',   // contains "probe"
    'agent:main:emptiness',        // contains "empty"
  ]) {
    assert.equal(isChatSession(key), true, `${key} must stay reachable in the drawer`);
  }
});

// The panel keeps its own copy of the STRUCTURAL rule (Bridge.qml's
// isRestorableSession) because it has to answer it about a key read off disk,
// before /sessions has ever replied. That copy is allowed to exist only as long
// as it stays identical to isInternalSessionKey, so check the literal here: if
// someone adds a sixth token on one side, this fails and names the other file.
test('Bridge.qml isRestorableSession still matches isInternalSessionKey', () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const qml = fs.readFileSync(
    path.join(__dirname, '..', 'quickshell', 'openclaw-sidebar', 'Bridge.qml'),
    'utf8'
  );
  const m = qml.match(/return !(\/[^/]+\/)\.test\(key\);/);
  assert.ok(m, 'could not find isRestorableSession\'s regex in Bridge.qml');
  assert.equal(
    m[1],
    '/:cron:|:run:|:hook:|:node:|:subagent:/',
    'Bridge.qml isRestorableSession has drifted from isInternalSessionKey in openclaw-ai-bridge.js'
  );
});
