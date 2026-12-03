#!/usr/bin/env node
/*
 * Tests for the bridge's AskUserQuestion / ACP elicitation handling
 * (isElicitationRequest / renderElicitation / elicitationDecline).
 *
 * What this pins down is a hang, not a cosmetic bug. The flyout's SSE stream
 * has no way to draw clickable options and route an answer back on the JSON-RPC
 * correlation id, so an elicitation request used to fall through to
 * `-32601 not supported` — which the SDK does not treat as an answer. The call
 * sat there and the whole turn hung until the 15-minute elicitation timeout
 * (the "popup hangs, have to reboot" bug). So the properties that matter are:
 *
 *   - a structured-input request is RECOGNISED, including by payload shape when
 *     the method name is generic, because an unrecognised one hangs the turn;
 *   - `session/request_permission` is NOT swallowed by the shape fallback — it
 *     carries an `options` array too, and it has its own auto-approve path
 *     above this one. Misfiring here would decline every tool permission;
 *   - the decline reply carries the request id and resolves under BOTH the ACP
 *     shape (`action`) and the permission shape (`outcome`), since whichever
 *     one the runtime reads is what unblocks it;
 *   - rendering never throws on a partial payload. This runs mid-turn on
 *     whatever the model sent, and a throw here would hang the turn it exists
 *     to protect.
 *
 * As in title-flags.test.js the function under test is not duplicated: the real
 * source text is lifted out of bin/openclaw-ai-bridge.js and evaluated, so
 * there is no second copy to drift.
 *
 *   node --test test/
 */
'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const BRIDGE = path.join(__dirname, '..', 'bin', 'openclaw-ai-bridge.js');

// --- lift the real block out of the bridge ----------------------------------
function elicitationSource() {
  const src = fs.readFileSync(BRIDGE, 'utf8');
  const start = src.indexOf('// ---- AskUserQuestion / ACP elicitation handling');
  const end = src.indexOf('// Token-by-token streaming via');
  assert.ok(start > 0, 'could not find the elicitation block in the bridge');
  assert.ok(end > start, 'could not find the end of the elicitation block');
  const block = src.slice(start, end);
  assert.match(block, /function isElicitationRequest/, 'block is missing isElicitationRequest');
  assert.match(block, /function renderElicitation/, 'block is missing renderElicitation');
  assert.match(block, /function elicitationDecline/, 'block is missing elicitationDecline');
  return block;
}

const { isElicitationRequest, renderElicitation, elicitationDecline } = (() => {
  const factory = new Function(
    `${elicitationSource()}
     return { isElicitationRequest, renderElicitation, elicitationDecline };`
  );
  return factory();
})();

// --- detection by method name ------------------------------------------------
test('a request is detected by its method name, in any of the spellings seen', () => {
  for (const method of [
    'session/elicit',
    'elicitation/create',
    'session/request_input',
    'session/requestInput',
    'session/user_input',
    'session/ask_user',
    'AskUserQuestion',
    'session/question',
  ]) {
    assert.ok(isElicitationRequest({ method, id: 1 }), `${method} should be detected`);
  }
});

test('an ordinary request is left alone', () => {
  for (const method of [
    'session/update',
    'fs/read_text_file',
    'fs/write_text_file',
    'terminal/create',
    'initialize',
  ]) {
    assert.equal(isElicitationRequest({ method, id: 1 }), false, `${method} should not be detected`);
  }
});

test('a malformed or empty object does not throw and is not detected', () => {
  for (const o of [null, undefined, {}, { method: null }, { method: 42 }, { params: null }]) {
    assert.equal(isElicitationRequest(o), false);
  }
});

// --- detection by payload shape ---------------------------------------------
test('a generic method carrying a structured payload is detected by shape', () => {
  const shapes = [
    { questions: [{ question: 'Which branch?' }] },
    { options: ['a', 'b'] },
    { requestedSchema: { type: 'object' } },
    { mode: 'form' },
    { mode: 'url' },
  ];
  for (const params of shapes) {
    assert.ok(
      isElicitationRequest({ method: 'session/prompt_user', id: 1, params }),
      `shape ${JSON.stringify(params)} should be detected`
    );
  }
});

test('a generic method with no structured payload is not detected by shape', () => {
  assert.equal(isElicitationRequest({ method: 'session/other', id: 1, params: { text: 'hi' } }), false);
  assert.equal(isElicitationRequest({ method: 'session/other', id: 1, params: { mode: 'stream' } }), false);
});

// This is the regression that would hurt most: request_permission also carries
// an `options` array, but it has its own auto-approve path above this branch.
// If the shape fallback claimed it, every tool permission would be declined.
test('session/request_permission is not claimed by the shape fallback', () => {
  const req = {
    method: 'session/request_permission',
    id: 7,
    params: {
      options: [
        { optionId: 'allow_once', kind: 'allow_once', name: 'Allow once' },
        { optionId: 'reject', kind: 'reject_once', name: 'Reject' },
      ],
    },
  };
  assert.equal(isElicitationRequest(req), false);
});

// --- rendering ---------------------------------------------------------------
test('a multi-question payload renders every question with numbered options', () => {
  const text = renderElicitation({
    questions: [
      { question: 'Which branch?', options: [{ label: 'master' }, { label: 'develop' }] },
      { question: 'Force push?', options: ['no', 'yes'] },
    ],
  });
  assert.match(text, /\*\*Which branch\?\*\*/);
  assert.match(text, /^1\. master$/m);
  assert.match(text, /^2\. develop$/m);
  assert.match(text, /\*\*Force push\?\*\*/);
  assert.match(text, /^1\. no$/m);
  assert.match(text, /^2\. yes$/m);
});

test('the reader is told why the question arrived as text', () => {
  const text = renderElicitation({ questions: [{ question: 'Pick one' }] });
  assert.match(text, /reply in your own words/i);
});

test('an option description is shown next to its label', () => {
  const text = renderElicitation({
    questions: [{ question: 'Pick', options: [{ label: 'Rebase', description: 'rewrites history' }] }],
  });
  assert.match(text, /1\. Rebase — rewrites history/);
});

test('an option with neither label nor description still renders identifiably', () => {
  const text = renderElicitation({ questions: [{ question: 'Pick', options: [{ optionId: 'opt_a' }] }] });
  assert.match(text, /1\. opt_a/);
});

test('the single-question shorthand shapes are accepted', () => {
  assert.match(renderElicitation({ question: 'Proceed?', options: ['y'] }), /\*\*Proceed\?\*\*/);
  assert.match(renderElicitation({ message: 'Proceed?' }), /\*\*Proceed\?\*\*/);
});

test('a question with no options renders as a bare question', () => {
  const text = renderElicitation({ questions: [{ question: 'Describe the goal' }] });
  assert.match(text, /\*\*Describe the goal\*\*/);
});

test('a question falls back to header, then to a positional label', () => {
  assert.match(renderElicitation({ questions: [{ header: 'Scope' }] }), /\*\*Scope\*\*/);
  assert.match(renderElicitation({ questions: [{}] }), /\*\*Question 1\*\*/);
});

// Rendering runs mid-turn on whatever the model sent. The call site wraps the
// render in a try so a throw cannot block the decline — the turn still unblocks
// — but it would swallow the question text, leaving the user looking at a
// question that was silently declined and never shown. So: never throw.
test('a partial or hostile payload renders without throwing', () => {
  for (const params of [
    undefined,
    null,
    {},
    { questions: [] },
    { questions: 'not-an-array' },
    { questions: [{ question: 'q', options: 'not-an-array' }] },
    { questions: [{ question: 'q', options: [null] }] },
    { options: ['orphan option, no question'] },
  ]) {
    assert.doesNotThrow(() => renderElicitation(params), `threw on ${JSON.stringify(params)}`);
    assert.equal(typeof renderElicitation(params), 'string');
  }
});

// --- the decline reply -------------------------------------------------------
test('the decline reply answers the right request, under both result shapes', () => {
  const reply = elicitationDecline(42, { questions: [] });
  assert.equal(reply.jsonrpc, '2.0');
  assert.equal(reply.id, 42, 'the reply must carry the request id or nothing is unblocked');
  // ACP elicitation shape and permission-style outcome shape, both present so
  // whichever the runtime reads resolves the call.
  assert.equal(reply.result.action, 'decline');
  assert.deepEqual(reply.result.outcome, { outcome: 'cancelled' });
  assert.equal(reply.error, undefined, 'an error reply is what used to hang the turn');
});

test('the decline reply is JSON-serialisable, since it goes out over stdio', () => {
  const reply = elicitationDecline('id-str', undefined);
  assert.doesNotThrow(() => JSON.stringify(reply));
  assert.equal(JSON.parse(JSON.stringify(reply)).id, 'id-str');
});

// --- the wiring in the bridge itself ----------------------------------------
// The helpers are only useful if the request handler actually consults them
// before the -32601 fallback. Assert the order in the real source text.
test('the bridge checks for an elicitation before falling through to -32601', () => {
  const src = fs.readFileSync(BRIDGE, 'utf8');
  const check = src.indexOf('isElicitationRequest(o)');
  const notSupported = src.indexOf("message: 'not supported'");
  assert.ok(check > 0, 'the handler never calls isElicitationRequest');
  assert.ok(notSupported > 0, 'could not find the -32601 fallback');
  assert.ok(check < notSupported, 'the elicitation branch must come before the -32601 fallback');
});
