#!/usr/bin/env node
/*
 * openclaw-ai-bridge — loopback data layer for the OpenClaw flyout panel.
 *
 * A tiny OpenAI-compatible HTTP service on 127.0.0.1 that lets the Quickshell
 * side panel (and any generic OpenAI client) talk to a local OpenClaw agent.
 *
 * It is also the flyout's AGENT REGISTRY: the same three endpoints serve every
 * bot the panel can talk to — OpenClaw, the coding-agent CLIs on this machine
 * (Claude Code, Codex, opencode, Gemini CLI, Aider), the local model runtimes
 * (LM Studio, LM Studio Bionic, Jan, Ollama, llama.cpp, vLLM, …) and the hosted
 * APIs — by taking an `agent` id. All endpoint/key/CLI knowledge stays here;
 * the panel never sees a URL or a key. See "agent registry" below.
 *
 * Endpoints (127.0.0.1):
 *   POST /v1/chat/completions  OpenAI-compatible. Streams the chosen agent's reply
 *                              as SSE deltas. Body may include "session": "<key>"
 *                              to target a session (default OPENCLAW_BRIDGE_SESSION)
 *                              and "agent": "<id>" to choose the bot (default
 *                              openclaw; the standard "model" field works too).
 *   GET  /agents               The picker's menu: label, accent, capabilities and
 *                              live reachability per agent. Never any keys/URLs.
 *   GET  /sessions?agent=<id>  Recent real chats, newest first (for the drawer).
 *   GET  /history?session=<k>&agent=<id>
 *                              Normalized, already-cleaned transcript for one session.
 *   GET  /v1/models            OpenAI model list (one synthetic model per agent).
 *
 * Streaming: token-by-token via the supported ACP bridge (`openclaw acp`), with
 * an automatic fallback to the one-shot `openclaw agent` path if ACP yields nothing.
 *
 * Loopback-only by design: anything local that can POST here can run agent turns.
 */
'use strict';

const http = require('http');
const https = require('https');
const fs = require('fs');
const { randomUUID } = require('crypto');
const { execFile, execFileSync, spawn } = require('child_process');
const net = require('net');

const HOST = '127.0.0.1';
const HOME = process.env.HOME || '/root';
const XDG_CONFIG = process.env.XDG_CONFIG_HOME || `${HOME}/.config`;
const XDG_STATE = process.env.XDG_STATE_HOME || `${HOME}/.local/state`;
const PORT = parseInt(process.env.OPENCLAW_BRIDGE_PORT || '8787', 10);

// Loopback-only guard. This bridge runs unauthenticated agent turns with tool
// permissions auto-approved, so the only thing between a web page and shell
// access on this machine is that a browser must not be able to reach it.
// `Access-Control-Allow-Origin: *` used to hand that away: a POST to
// /v1/chat/completions with the default `text/plain` content type is a CORS
// *simple* request, so no preflight is sent, any page you visited could start a
// turn, and ACAO let it read the streamed reply back. Two rules close it, and
// no CORS header is sent anywhere any more:
//   - a request carrying `Origin` is browser-initiated -> refuse it;
//   - `Host` must name this loopback listener -> blocks DNS rebinding, where a
//     hostile name resolves to 127.0.0.1 for clients CORS never covered.
// The real client is curl/XMLHttpRequest from the QML panel: no `Origin`, and a
// literal `127.0.0.1:<port>` Host. It is unaffected. A browser client would
// need a shared bearer token (OPENCLAW_BRIDGE_TOKEN), not CORS.
const ALLOWED_HOSTS = new Set([`127.0.0.1:${PORT}`, `localhost:${PORT}`, `[::1]:${PORT}`]);
const DEFAULT_SESSION = process.env.OPENCLAW_BRIDGE_SESSION || 'agent:main:ai-flyout';
const AGENT_TIMEOUT = process.env.OPENCLAW_BRIDGE_TIMEOUT || '600';
const MODEL_ID = 'openclaw';

// Retry a turn that failed for a transient reason (gateway restart / OOM kill /
// provider failover mid-turn). The gateway auto-clears the session after such a
// failure, so a fresh retry almost always succeeds.
// Retries default high + a moderate delay because the #1 transient here is a
// TURN-CLAIM COLLISION: the flyout shares its gateway session with the main
// agent, so while the main agent is mid-turn the gateway rejects a flyout turn
// with "already has an active turn claim". That is NOT a failure — the claim
// frees the instant the main turn ends — so we must WAIT IT OUT and retry,
// not surface "(no reply)". 8 retries x 2s ≈ 16s of patience covers a normal
// turn; a very long main turn just needs a resend.
const AGENT_RETRIES = parseInt(process.env.OPENCLAW_BRIDGE_RETRIES || '8', 10);
const RETRY_DELAY_MS = parseInt(process.env.OPENCLAW_BRIDGE_RETRY_DELAY_MS || '2000', 10);
const TRANSIENT_RE = /FailoverError|Claude CLI failed|gateway (restart|shutdown|restarting)|UNAVAILABLE|ECONNREFUSED|ECONNRESET|socket hang up|EPIPE|active run|active turn claim|turn claim|already has an active|Command failed|exited before reply|non-?zero exit|timed? ?out/i;

const sleep = ms => new Promise(r => setTimeout(r, ms));
const firstLine = e => String((e && e.message) || e || '').split('\n')[0];

// Token-by-token streaming via `openclaw acp`, unless disabled (falls back to one-shot).
const STREAM_ENABLED = (process.env.OPENCLAW_BRIDGE_STREAM || '1') !== '0';
// Auto-approve tool-permission prompts during a turn, matching the one-shot
// `openclaw agent` path (the flyout session is already tool-capable and loopback-only).
const ACP_AUTO_APPROVE = (process.env.OPENCLAW_BRIDGE_ACP_APPROVE || '1') !== '0';
const ACP_WORKSPACE =
  process.env.OPENCLAW_BRIDGE_CWD || `${process.env.HOME || '/root'}/.openclaw/workspace`;

// Session transcripts live in a single SQLite store (OpenClaw 2026.8.x+).
// `openclaw sessions list --json` emits a `sessionId`; read transcript rows by it.
const SESSION_DB =
  process.env.OPENCLAW_BRIDGE_SESSION_DB ||
  `${process.env.HOME || '/root'}/.openclaw/agents/main/agent/openclaw-agent.sqlite`;

// ---- OpenClaw gateway auto-start -------------------------------------------
// If a turn arrives while the gateway is down, start it (systemd --user unit
// first, then `openclaw gateway start`) and wait for its port. So the flyout can
// bring OpenClaw up on its own. Disable with OPENCLAW_BRIDGE_AUTOSTART_GATEWAY=0.
const GATEWAY_HOST = process.env.OPENCLAW_GATEWAY_HOST || '127.0.0.1';
const GATEWAY_PORT = parseInt(process.env.OPENCLAW_GATEWAY_PORT || '18789', 10);
const GATEWAY_WAIT_MS = parseInt(process.env.OPENCLAW_BRIDGE_GATEWAY_WAIT || '30000', 10);
const AUTOSTART_GATEWAY = (process.env.OPENCLAW_BRIDGE_AUTOSTART_GATEWAY || '1') !== '0';
let gatewayStarting = null; // de-dupes concurrent starts

function portOpen(host, port, timeoutMs = 800) {
  return new Promise(resolve => {
    const sock = new net.Socket();
    let settled = false;
    const done = v => { if (!settled) { settled = true; sock.destroy(); resolve(v); } };
    sock.setTimeout(timeoutMs);
    sock.once('connect', () => done(true));
    sock.once('timeout', () => done(false));
    sock.once('error', () => done(false));
    sock.connect(port, host);
  });
}

function startGateway() {
  return new Promise(res => {
    execFile('systemctl', ['--user', 'start', 'openclaw-gateway.service'], { timeout: 30000 }, err => {
      if (err) execFile('openclaw', ['gateway', 'start'], { timeout: 30000 }, () => res());
      else res();
    });
  }).then(async () => {
    const deadline = Date.now() + GATEWAY_WAIT_MS;
    while (Date.now() < deadline) {
      if (await portOpen(GATEWAY_HOST, GATEWAY_PORT)) { console.log('[bridge] gateway is up'); return true; }
      await sleep(700);
    }
    console.log('[bridge] gateway did not come up within ' + GATEWAY_WAIT_MS + 'ms');
    return false;
  });
}

// Ensure the gateway is up before a turn. onStarting() fires once if we boot it
// (so the flyout can show a status line). Resolves true when reachable.
async function ensureGatewayUp(onStarting) {
  if (await portOpen(GATEWAY_HOST, GATEWAY_PORT)) return true;
  if (onStarting) { try { onStarting(); } catch (_) {} }
  console.log('[bridge] gateway down — starting it');
  if (!gatewayStarting) gatewayStarting = startGateway().finally(() => { gatewayStarting = null; });
  return gatewayStarting;
}

// ---- transcript cleaning (single source of truth) --------------------------
// The CLI prepends a "[Working directory: …]" banner to user turns, and the
// harness injects pure-machinery rows ("reply with exact …", NO_REPLY, etc.).
// Clean both HERE so /history returns display-ready text and the QML client can
// stay a thin append — there's no second filter to keep in sync.

// Strip the leading working-directory banner but KEEP the user's real text.
function cleanContent(s) {
  return String(s || '').replace(/^\s*\[Working directory:[^\]]*\]\s*/, '');
}

// True if a (cleaned) message is pure harness machinery with nothing to show.
function isPureMachinery(s) {
  const t = String(s || '').trim();
  if (!t.length) return true;
  if (/^reply with (only|exact)/i.test(t)) return true;
  if (/^Output only the token/i.test(t)) return true;
  if (t === 'NO_REPLY' || t === 'no_reply') return true;
  return false;
}

// ---- turn execution --------------------------------------------------------

function lastUserMessage(messages) {
  if (!Array.isArray(messages)) return '';
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (m && m.role === 'user') {
      if (typeof m.content === 'string') return m.content;
      if (Array.isArray(m.content)) {
        return m.content.map(p => (typeof p === 'string' ? p : p.text || '')).join('');
      }
    }
  }
  return '';
}

// One-shot turn via `openclaw agent --json`.
function runAgent(message, sessionKey) {
  return new Promise((resolve, reject) => {
    execFile(
      'openclaw',
      ['agent', '--json', '--session-key', sessionKey, '--timeout', AGENT_TIMEOUT, '--message', message],
      { maxBuffer: 64 * 1024 * 1024, timeout: (parseInt(AGENT_TIMEOUT, 10) + 30) * 1000 },
      (err, stdout, stderr) => {
        if (err && !stdout) return reject(new Error(stderr || err.message));
        try {
          const d = JSON.parse(stdout);
          const text =
            d?.result?.meta?.finalAssistantVisibleText ||
            (Array.isArray(d?.result?.payloads)
              ? d.result.payloads.map(p => p.text || '').join('')
              : '') ||
            d?.summary ||
            '(no reply)';
          resolve(text);
        } catch (e) {
          reject(new Error('Could not parse openclaw output: ' + e.message + '\n' + stdout));
        }
      }
    );
  });
}

// One-shot turn with a retry on transient failures. The gateway clears the
// session after a failed reused turn, so the retry starts clean.
async function runAgentResilient(message, sessionKey) {
  let lastErr;
  for (let attempt = 0; attempt <= AGENT_RETRIES; attempt++) {
    try {
      return await runAgent(message, sessionKey);
    } catch (e) {
      lastErr = e;
      const transient = TRANSIENT_RE.test(e && e.message ? e.message : '');
      if (!transient || attempt === AGENT_RETRIES) break;
      console.log(
        `[bridge] transient turn failure (attempt ${attempt + 1}/${AGENT_RETRIES + 1}), retrying in ${RETRY_DELAY_MS}ms: ${firstLine(e)}`
      );
      await sleep(RETRY_DELAY_MS);
    }
  }
  throw lastErr;
}

// Stream a turn through the ACP bridge, invoking onEvent({kind,text}) per update:
//   kind 'content' — visible assistant text (counts toward the streamed total, so
//                    the one-shot fallback only fires on a genuinely empty turn).
//   kind 'status'  — transient tool/thinking activity (shown live, never persisted).
// Resolves with the number of content chars streamed; rejects on spawn/protocol
// failure so the caller can fall back to one-shot.
function runAgentStreaming(message, sessionKey, onEvent) {
  return new Promise((resolve, reject) => {
    let settled = false;
    const finish = (fn, arg) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { child.stdin.end(); } catch (_) {}
      try { child.kill(); } catch (_) {}
      fn(arg);
    };

    const child = spawn('openclaw', ['acp', '--session', sessionKey], {
      stdio: ['pipe', 'pipe', 'ignore'],
    });
    child.on('error', e => finish(reject, new Error('acp spawn failed: ' + e.message)));

    const timer = setTimeout(
      () => finish(reject, new Error('acp turn timeout')),
      (parseInt(AGENT_TIMEOUT, 10) + 30) * 1000
    );

    let streamed = 0;
    let nextId = 1;
    const pending = new Map();
    const send = obj => {
      try { child.stdin.write(JSON.stringify(obj) + '\n'); } catch (_) {}
    };
    const rpc = (method, params) =>
      new Promise((res, rej) => {
        const id = nextId++;
        pending.set(id, { res, rej });
        send({ jsonrpc: '2.0', id, method, params });
      });

    let buf = '';
    child.stdout.on('data', d => {
      buf += d.toString();
      let nl;
      while ((nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        let o;
        try { o = JSON.parse(line); } catch (_) { continue; }
        // response to one of our requests
        if (o.id != null && pending.has(o.id)) {
          const p = pending.get(o.id);
          pending.delete(o.id);
          if (o.error) p.rej(new Error(JSON.stringify(o.error)));
          else p.res(o.result);
          continue;
        }
        // streaming notification
        if (o.method === 'session/update' && o.params && o.params.update) {
          const u = o.params.update;
          const su = u.sessionUpdate;
          const emit = ev => { try { onEvent(ev); } catch (_) {} };
          if (su === 'agent_message_chunk' && u.content && typeof u.content.text === 'string') {
            streamed += u.content.text.length;
            emit({ kind: 'content', text: u.content.text });
          } else if (su === 'agent_thought_chunk' && u.content && typeof u.content.text === 'string') {
            const t = u.content.text.replace(/\s+/g, ' ').trim();
            if (t) emit({ kind: 'status', text: '\u{1F4AD} ' + t.slice(0, 160) });
          } else if (su === 'tool_call') {
            const label = (u.title || u.kind || u.toolCallId || 'tool')
              .toString().replace(/\s+/g, ' ').trim().slice(0, 120);
            emit({ kind: 'status', text: '\u{2699} ' + label });
          }
          // tool_call_update (completed/failed) intentionally not surfaced — the
          // next tool_call or the assistant text replaces the activity line.
          continue;
        }
        // server -> client request (e.g. permission prompt): keep the turn moving
        if (o.method && o.id != null) {
          if (o.method === 'session/request_permission') {
            const opts = (o.params && o.params.options) || [];
            let pick = null;
            if (ACP_AUTO_APPROVE) {
              pick =
                opts.find(x => /allow.*once|allow$|allow_once/i.test(x.optionId || '')) ||
                opts.find(x => (x.kind || '').includes('allow')) ||
                opts[0];
            }
            if (pick) send({ jsonrpc: '2.0', id: o.id, result: { outcome: { outcome: 'selected', optionId: pick.optionId } } });
            else send({ jsonrpc: '2.0', id: o.id, result: { outcome: { outcome: 'cancelled' } } });
          } else {
            send({ jsonrpc: '2.0', id: o.id, error: { code: -32601, message: 'not supported' } });
          }
          continue;
        }
      }
    });

    child.on('exit', () => {
      finish(streamed > 0 ? resolve : reject, streamed > 0 ? streamed : new Error('acp exited before reply'));
    });

    (async () => {
      try {
        await rpc('initialize', {
          protocolVersion: 1,
          clientCapabilities: { fs: { readTextFile: false, writeTextFile: false } },
        });
        const sess = await rpc('session/new', { cwd: ACP_WORKSPACE, mcpServers: [] });
        await rpc('session/prompt', {
          sessionId: sess.sessionId,
          prompt: [{ type: 'text', text: message }],
        });
        finish(resolve, streamed);
      } catch (e) {
        finish(streamed > 0 ? resolve : reject, streamed > 0 ? streamed : e);
      }
    })();
  });
}

// ---- session listing + transcript reading ----------------------------------

// Read `openclaw sessions list --json` once; returns the raw sessions array.
function sessionIndex() {
  return new Promise(resolve => {
    execFile(
      'openclaw',
      ['sessions', 'list', '--json', '--limit', '200'],
      { maxBuffer: 16 * 1024 * 1024 },
      (err, stdout) => {
        if (err || !stdout) return resolve([]);
        try {
          const d = JSON.parse(stdout);
          resolve(Array.isArray(d.sessions) ? d.sessions : []);
        } catch (e) {
          resolve([]);
        }
      }
    );
  });
}

// Fetch the raw newline-joined event_json rows for one sessionId, in order.
// -readonly so a concurrent gateway write never blocks/corrupts the read.
function transcriptRaw(sessionId) {
  if (!sessionId) return '';
  try {
    return execFileSync(
      'sqlite3',
      [
        '-readonly',
        SESSION_DB,
        `SELECT event_json FROM transcript_events WHERE session_id='${String(sessionId).replace(/'/g, "''")}' ORDER BY seq;`,
      ],
      { maxBuffer: 64 * 1024 * 1024, encoding: 'utf8' }
    );
  } catch (e) {
    return '';
  }
}

// Parse a transcript (raw newline-delimited event JSON) into display-ready
// [{role, content}] (user/assistant only), banner stripped + machinery dropped.
function parseTranscript(raw) {
  const out = [];
  if (!raw) return out;
  for (const line of raw.split('\n')) {
    const t = line.trim();
    if (!t) continue;
    let o;
    try {
      o = JSON.parse(t);
    } catch (e) {
      continue;
    }
    if (o.type !== 'message' || !o.message) continue;
    const m = o.message;
    if (m.role !== 'user' && m.role !== 'assistant') continue;
    let text = '';
    const c = m.content;
    if (typeof c === 'string') text = c;
    else if (Array.isArray(c)) text = c.map(p => (typeof p === 'string' ? p : (p && p.text) || '')).join('');
    text = cleanContent(text).trim();
    if (isPureMachinery(text)) continue;
    out.push({ role: m.role, content: text });
  }
  return out;
}

// Derive a drawer title from the first genuinely human user message.
// Strong Ladywell-case tokens. We flag the drawer title with a scales prefix
// only when the case is a SUBSTANTIAL topic — a single passing mention (e.g. a
// Home-Assistant chat that referenced it once) must not brand the whole session.
// So we count distinct token hits and require a threshold.
const CASE_TOKENS = /ladywell|brethertons|jenner-?group|N60YX353|230743|mweston|matt weston|defence and counterclaim|counterclaim|freeholder|section 22|service charge|forfeiture/gi;

function titleFor(sessionId) {
  const raw = transcriptRaw(sessionId);
  const msgs = parseTranscript(raw);
  const firstUser = msgs.find(m => m.role === 'user');
  if (!firstUser) return null;
  let title = firstUser.content.replace(/\s+/g, ' ').slice(0, 60);
  // Count case-token hits across the transcript. Observed distribution: the
  // case-dominated chats score 300-1100+, incidental mentions score <=170.
  // >=100 flags only sessions where Ladywell is the dominant topic, so the flag
  // stays useful for finding *the* legal chat. Tunable if it under/over-flags.
  const hits = (raw.match(CASE_TOKENS) || []).length;
  if (hits >= 100) title = '⚖ Ladywell — ' + title;
  return title;
}

// Which session keys are real, user-facing chats worth listing in the drawer.
// Internal/derived sessions (cron jobs + their runs, throwaway probe/test keys)
// are noise that "does nothing" when clicked.
function isChatSession(key) {
  if (!key) return false;
  if (/:cron:|:run:|:hook:|:node:|:subagent:/.test(key)) return false;
  const name = key.replace(/^agent:[^:]+:/, '');
  if (/test|diag|probe|selftest|healthprobe|flytest|\bempty\b/i.test(name)) return false;
  if (/^flyout-\d/i.test(name)) return false;
  return true;
}

// ---- agent registry --------------------------------------------------------
// Which bots the header picker offers, and how each one is actually reached.
//
// The panel deliberately learns NOTHING new here. It still speaks only
// /v1/chat/completions, /sessions and /history — it just passes an `agent` id
// along, and reads a display-only description of each agent from /agents (label,
// accent, capabilities, reachability). Every base URL, API key, CLI flag and
// streaming quirk lives in this file, which is why adding a bot is a registry
// entry plus, at most, one adapter. API keys never cross the process boundary.
//
// Kinds (one adapter each):
//   openclaw    the local OpenClaw agent — ACP streaming + the SQLite transcript
//               store. The original path, unchanged.
//   openai      anything speaking OpenAI-compatible /v1/chat/completions:
//               LM Studio, LM Studio Bionic, Jan, Ollama, llama.cpp, vLLM, and
//               the hosted ones (OpenAI, Gemini's compat endpoint, OpenRouter,
//               Groq, the Hugging Face router).
//   anthropic   the Anthropic Messages API — different SSE shape, x-api-key.
//   claude-cli  Claude Code on THIS machine, driven headless through
//               `claude -p --output-format stream-json`. Real tools, real
//               resumable sessions, and no API key: it uses your existing login.
//   cli         the same idea for every other coding-agent CLI — Codex,
//               opencode, Gemini CLI, Aider. `args`/`resumeArgs` say how to
//               invoke it, `stream` picks the line-parser, and a CLI with no
//               event format at all just streams its stdout (`"text"`). Like
//               Claude Code these carry no key: they reuse the login you
//               already did in a terminal.
//
// Not every agent belongs in every picker, so `agentsPublic` hides the ones that
// aren't yours rather than the ones that are merely down — see hiddenFromPicker.
//
// Only OpenClaw has a transcript database of its own. For every other agent the
// bridge keeps the conversation in a small JSONL store (`chatStore` below) and
// serves it through the SAME /sessions + /history endpoints — that is what makes
// the drawer, the live poll, "✚ New chat" and session switching behave
// identically no matter which bot is selected.
//
// User overrides live in agents.json (see config/agents.json.example): entries
// are merged by `id`, so you can retune one field, disable a built-in with
// `"enabled": false`, or add a brand-new agent. Nothing here requires that file
// to exist.
const AGENTS_FILE = process.env.OPENCLAW_FLYOUT_AGENTS || `${XDG_CONFIG}/openclaw-flyout/agents.json`;
const KEYS_FILE = process.env.OPENCLAW_FLYOUT_KEYS || `${XDG_CONFIG}/openclaw-flyout/keys.json`;
const CHAT_STORE = process.env.OPENCLAW_FLYOUT_STORE || `${XDG_STATE}/openclaw-flyout/chats`;
// How much of a stored conversation to replay to a stateless HTTP agent. Local
// models have small context windows and every turn re-sends the whole tail, so
// this is a cost/coherence knob, not a limit on what we keep (the store is full).
const CONTEXT_MESSAGES = parseInt(process.env.OPENCLAW_FLYOUT_CONTEXT || '40', 10);

const BUILTIN_AGENTS = [
  {
    id: 'openclaw',
    label: 'OpenClaw',
    kind: 'openclaw',
    accent: '#cba6f7', // mauve — the flyout's original accent
    icon: '',
    default: true,
    // ↗ hand-off: only OpenClaw has a TUI that can adopt the same session.
    terminal: true,
    // The claudebar strip at the bottom reports the CLAUDE plan's quota. It is
    // meaningful only for agents that spend it — OpenClaw's main agent and Claude
    // Code. Showing "session 41%" under a local llama would be a lie about a
    // budget that model does not touch.
    usage: true,
  },
  {
    // "yourself" — Claude Code, headless, on this machine. No API key: the CLI
    // reuses the login you already have. Tools are restricted to read-only by
    // default because ANY local process can POST a turn to this bridge; widen
    // via agents.json if you want the panel to be able to edit files.
    id: 'claude-code',
    label: 'Claude Code',
    kind: 'claude-cli',
    accent: '#d97757',
    icon: 'claude.svg',
    bin: 'claude',
    model: '', // '' = whatever the CLI's own default is
    permissionMode: 'default',
    allowedTools: 'Read,Glob,Grep,WebSearch,WebFetch',
    extraArgs: [],
    cwd: '', // '' = $HOME
    terminal: true,
    usage: true, // same Claude subscription claudebar reads

    // ↗ "continue in a terminal". The resume form is used once this chat has a CLI
    // session, so the terminal picks up the very same conversation.
    terminalCmd: 'claude',
    terminalResumeCmd: 'claude --resume {cliSession}',
  },
  // ---- the other coding-agent CLIs on this machine. Same deal as Claude Code:
  // real tools, their own resumable sessions, and no key in this file — each one
  // reuses the login you already did in a terminal. They are hidden from the
  // picker unless their binary is actually installed.
  {
    id: 'codex',
    label: 'Codex CLI',
    kind: 'cli',
    stream: 'codex',
    accent: '#cdd6f4',
    icon: 'openai.svg',
    bin: 'codex',
    // `-` = read the prompt from stdin. read-only sandbox for the same reason
    // Claude Code ships read-only: anything local that reaches the bridge can
    // drive this. Widen with `sandbox` in agents.json once JAN-15 is in.
    args: ['exec', '--json', '--skip-git-repo-check', '--sandbox', 'read-only', '-'],
    resumeArgs: ['exec', 'resume', '{session}', '--json', '--skip-git-repo-check', '--sandbox', 'read-only', '-'],
    authFile: '~/.codex/auth.json',
    apiKeyEnv: 'OPENAI_API_KEY',
    authHint: 'Codex is installed but not signed in — run `codex login`.',
    terminal: true,
    terminalCmd: 'codex',
    terminalResumeCmd: 'codex resume {cliSession}',
  },
  {
    id: 'opencode',
    label: 'opencode',
    kind: 'cli',
    stream: 'opencode',
    accent: '#eba0ac',
    icon: '',
    bin: 'opencode',
    // Prompt on stdin (verified: `opencode run --format json` with no message
    // argument reads it). Text parts arrive whole rather than as token deltas,
    // so the status ticker carries the wait and the reply lands in one piece.
    args: ['run', '--format', 'json'],
    resumeArgs: ['run', '--format', 'json', '-s', '{session}'],
    terminal: true,
    terminalCmd: 'opencode',
    terminalResumeCmd: 'opencode --session {cliSession}',
  },
  {
    id: 'gemini-cli',
    label: 'Gemini CLI',
    kind: 'cli',
    stream: 'text', // no JSONL event mode; stdout is the reply
    accent: '#89dceb',
    icon: 'gemini.svg',
    bin: 'gemini',
    args: ['-p', '{prompt}'],
    // No resume form: the CLI has no session id to carry, so each turn is fresh.
    // The stored transcript still shows the whole conversation in the panel.
    apiKeyEnv: 'GEMINI_API_KEY',
    terminal: true,
    terminalCmd: 'gemini',
  },
  {
    id: 'aider',
    label: 'Aider',
    kind: 'cli',
    stream: 'text',
    accent: '#f5e0dc',
    icon: '',
    bin: 'aider',
    // --no-auto-commits because a chat panel must not write git history behind
    // your back; drop it in agents.json if you want Aider's usual behaviour.
    args: ['--message', '{prompt}', '--no-pretty', '--no-stream', '--no-auto-commits', '--yes-always'],
    hint: 'Aider works inside a repo — set `cwd` in agents.json.',
    terminal: true,
    terminalCmd: 'aider',
  },
  {
    id: 'lmstudio',
    label: 'LM Studio',
    kind: 'openai',
    accent: '#89b4fa',
    icon: '',
    baseUrl: 'http://127.0.0.1:1234/v1',
    model: '', // '' = ask /v1/models and use whatever is loaded
    hint: 'Start the server: `lms server start` (or the Developer tab).',
  },
  {
    // Bionic is a SEPARATE app from LM Studio that shares the same inference
    // runtime, so the two cannot run at once and both land on port 1234. It is
    // listed separately because it is a different bot to talk to; whichever of
    // the two is running is the one that answers. Bionic publishes no documented
    // local API of its own, so this entry assumes the LM Studio server port —
    // retune `baseUrl` in agents.json if yours differs.
    id: 'bionic',
    label: 'LM Studio Bionic',
    kind: 'openai',
    accent: '#74c7ec',
    icon: '',
    baseUrl: 'http://127.0.0.1:1234/v1',
    model: '',
    hint: 'Bionic and LM Studio share one runtime — only one can serve port 1234.',
  },
  {
    id: 'jan',
    label: 'Jan',
    kind: 'openai',
    accent: '#a6e3a1',
    icon: 'jan.png',
    baseUrl: 'http://127.0.0.1:1337/v1',
    model: '',
    hint: 'Enable Jan → Settings → Local API Server.',
  },
  {
    id: 'ollama',
    label: 'Ollama',
    kind: 'openai',
    accent: '#f9e2af',
    icon: '',
    baseUrl: 'http://127.0.0.1:11434/v1',
    model: '',
    hint: 'Runs as a service: `ollama serve`.',
  },
  {
    id: 'llamacpp',
    label: 'llama.cpp',
    kind: 'openai',
    accent: '#fab387',
    icon: '',
    baseUrl: 'http://127.0.0.1:8080/v1',
    model: '',
    hint: 'Start with `llama-server -m <model.gguf>`.',
  },
  {
    id: 'vllm',
    label: 'vLLM',
    kind: 'openai',
    accent: '#94e2d5',
    icon: '',
    baseUrl: 'http://127.0.0.1:8000/v1',
    model: '',
    hint: 'Start with `vllm serve <model>`.',
  },
  // ---- the long tail of local runtimes. `optional` keeps these out of the
  // picker until their port is up or you have chatted with them once, so the
  // list stays as short as the machine it is running on.
  {
    id: 'gpt4all',
    label: 'GPT4All',
    kind: 'openai',
    accent: '#a6e3a1',
    icon: '',
    baseUrl: 'http://127.0.0.1:4891/v1',
    model: '',
    optional: true,
    hint: 'Enable Settings → Application → Local API Server.',
  },
  {
    id: 'koboldcpp',
    label: 'KoboldCpp',
    kind: 'openai',
    accent: '#f38ba8',
    icon: '',
    baseUrl: 'http://127.0.0.1:5001/v1',
    model: '',
    optional: true,
    hint: 'KoboldCpp serves an OpenAI-compatible API on 5001 by default.',
  },
  {
    id: 'textgen',
    label: 'Text generation WebUI',
    kind: 'openai',
    accent: '#cba6f7',
    icon: '',
    baseUrl: 'http://127.0.0.1:5000/v1',
    model: '',
    optional: true,
    hint: 'Start it with `--api`.',
  },
  {
    // Shares llama.cpp's default port, so only one of the two can be up. Listed
    // separately because it is a different server with different models.
    id: 'localai',
    label: 'LocalAI',
    kind: 'openai',
    accent: '#89b4fa',
    icon: '',
    baseUrl: 'http://127.0.0.1:8080/v1',
    model: '',
    optional: true,
    hint: 'LocalAI and llama.cpp both default to port 8080 — only one can serve it.',
  },
  // ---- hosted APIs. Each needs a key, and stays hidden from the picker until
  // one is present (env var, or keys.json). See `apiKeyFor`.
  {
    id: 'anthropic',
    label: 'Claude (API)',
    kind: 'anthropic',
    accent: '#f38ba8',
    icon: 'claude.svg',
    baseUrl: 'https://api.anthropic.com/v1',
    model: 'claude-sonnet-5',
    maxTokens: 8192,
    apiKeyEnv: 'ANTHROPIC_API_KEY',
  },
  {
    id: 'openai',
    label: 'ChatGPT (API)',
    kind: 'openai',
    accent: '#74c7ec',
    icon: 'openai.svg',
    baseUrl: 'https://api.openai.com/v1',
    model: 'gpt-5',
    apiKeyEnv: 'OPENAI_API_KEY',
  },
  {
    id: 'gemini',
    label: 'Gemini',
    kind: 'openai',
    accent: '#89b4fa',
    icon: 'gemini.svg',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    model: 'gemini-2.5-pro',
    apiKeyEnv: 'GEMINI_API_KEY',
  },
  {
    id: 'openrouter',
    label: 'OpenRouter',
    kind: 'openai',
    accent: '#b4befe',
    icon: '',
    baseUrl: 'https://openrouter.ai/api/v1',
    model: 'anthropic/claude-sonnet-5',
    apiKeyEnv: 'OPENROUTER_API_KEY',
  },
  {
    id: 'groq',
    label: 'Groq',
    kind: 'openai',
    accent: '#f5c2e7',
    icon: '',
    baseUrl: 'https://api.groq.com/openai/v1',
    model: 'llama-3.3-70b-versatile',
    apiKeyEnv: 'GROQ_API_KEY',
  },
  {
    id: 'huggingface',
    label: 'Hugging Face',
    kind: 'openai',
    accent: '#fab387',
    icon: 'huggingface.svg',
    baseUrl: 'https://router.huggingface.co/v1',
    model: 'meta-llama/Llama-3.3-70B-Instruct',
    apiKeyEnv: 'HF_TOKEN',
  },
  // Every one of these is OpenAI-compatible, so they cost a registry entry and
  // no code at all. All stay hidden until a key exists, which is why the list
  // can be generous without making the picker longer for anyone.
  {
    id: 'xai',
    label: 'Grok',
    kind: 'openai',
    accent: '#cdd6f4',
    icon: '',
    baseUrl: 'https://api.x.ai/v1',
    model: 'grok-4',
    apiKeyEnv: 'XAI_API_KEY',
  },
  {
    id: 'deepseek',
    label: 'DeepSeek',
    kind: 'openai',
    accent: '#89b4fa',
    icon: '',
    baseUrl: 'https://api.deepseek.com/v1',
    model: 'deepseek-chat',
    apiKeyEnv: 'DEEPSEEK_API_KEY',
  },
  {
    id: 'mistral',
    label: 'Mistral',
    kind: 'openai',
    accent: '#fab387',
    icon: '',
    baseUrl: 'https://api.mistral.ai/v1',
    model: 'mistral-large-latest',
    apiKeyEnv: 'MISTRAL_API_KEY',
  },
  {
    id: 'qwen',
    label: 'Qwen',
    kind: 'openai',
    accent: '#cba6f7',
    icon: '',
    baseUrl: 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1',
    model: 'qwen-max',
    apiKeyEnv: 'DASHSCOPE_API_KEY',
  },
  {
    id: 'zai',
    label: 'Z.ai (GLM)',
    kind: 'openai',
    accent: '#94e2d5',
    icon: '',
    baseUrl: 'https://api.z.ai/api/paas/v4',
    model: 'glm-4.6',
    apiKeyEnv: 'ZAI_API_KEY',
  },
  {
    id: 'moonshot',
    label: 'Kimi',
    kind: 'openai',
    accent: '#f5c2e7',
    icon: '',
    baseUrl: 'https://api.moonshot.ai/v1',
    model: 'kimi-k2-turbo-preview',
    apiKeyEnv: 'MOONSHOT_API_KEY',
  },
  {
    id: 'cerebras',
    label: 'Cerebras',
    kind: 'openai',
    accent: '#f38ba8',
    icon: '',
    baseUrl: 'https://api.cerebras.ai/v1',
    model: 'llama-3.3-70b',
    apiKeyEnv: 'CEREBRAS_API_KEY',
  },
  {
    id: 'together',
    label: 'Together',
    kind: 'openai',
    accent: '#b4befe',
    icon: '',
    baseUrl: 'https://api.together.xyz/v1',
    model: 'meta-llama/Llama-3.3-70B-Instruct-Turbo',
    apiKeyEnv: 'TOGETHER_API_KEY',
  },
  {
    id: 'fireworks',
    label: 'Fireworks',
    kind: 'openai',
    accent: '#f9e2af',
    icon: '',
    baseUrl: 'https://api.fireworks.ai/inference/v1',
    model: 'accounts/fireworks/models/llama-v3p3-70b-instruct',
    apiKeyEnv: 'FIREWORKS_API_KEY',
  },
  {
    id: 'perplexity',
    label: 'Perplexity',
    kind: 'openai',
    accent: '#89dceb',
    icon: '',
    baseUrl: 'https://api.perplexity.ai',
    model: 'sonar-pro',
    apiKeyEnv: 'PERPLEXITY_API_KEY',
  },
];

function readJsonFile(p) {
  try {
    return JSON.parse(fs.readFileSync(p, 'utf8'));
  } catch (e) {
    if (e && e.code !== 'ENOENT') console.error(`[bridge] ignoring unreadable ${p}: ${firstLine(e)}`);
    return null;
  }
}

// Merge agents.json over the built-ins (by id) and re-read when the file changes.
// mtime-gated so /agents can be polled by the panel without a syscall storm.
let agentsCache = { mtime: -1, list: null };
function agents() {
  let mtime = 0;
  try { mtime = fs.statSync(AGENTS_FILE).mtimeMs; } catch (_) { mtime = 0; }
  if (agentsCache.list && agentsCache.mtime === mtime) return agentsCache.list;
  const merged = BUILTIN_AGENTS.map(a => ({ ...a }));
  const cfg = mtime ? readJsonFile(AGENTS_FILE) : null;
  const overrides = cfg && Array.isArray(cfg.agents) ? cfg.agents : [];
  for (const o of overrides) {
    if (!o || typeof o.id !== 'string') continue;
    const i = merged.findIndex(a => a.id === o.id);
    if (i >= 0) merged[i] = { ...merged[i], ...o };
    else merged.push({ ...o });
  }
  const list = merged.filter(a => a.enabled !== false && a.id && a.kind);
  // `default: true` in the config moves the picker's default; last one wins.
  agentsCache = { mtime, list };
  return list;
}

function defaultAgent() {
  const list = agents();
  return list.filter(a => a.default).pop() || list[0];
}

// Resolve an id from the panel. Also accepts the OpenAI `model` field, so a
// generic client can pick a bot with `{"model": "lmstudio"}`.
function resolveAgent(id) {
  if (!id || typeof id !== 'string') return defaultAgent();
  return agents().find(a => a.id === id) || defaultAgent();
}

// Key lookup order: explicit env var, then keys.json (keyed by agent id OR by
// the env var name). Kept out of agents.json so that file stays shareable.
function apiKeyFor(a) {
  if (a.apiKey) return a.apiKey; // escape hatch; not recommended
  if (a.apiKeyEnv && process.env[a.apiKeyEnv]) return process.env[a.apiKeyEnv];
  const keys = readJsonFile(KEYS_FILE) || {};
  return keys[a.id] || (a.apiKeyEnv ? keys[a.apiKeyEnv] : '') || '';
}

// Is this agent's endpoint on the loopback interface? Decides whether "ready"
// means "a port is open" or "a key is configured".
function localEndpoint(a) {
  if (!a.baseUrl) return null;
  try {
    const u = new URL(a.baseUrl);
    if (!/^(127\.0\.0\.1|localhost|\[?::1\]?|0\.0\.0\.0)$/.test(u.hostname)) return null;
    return {
      host: u.hostname.replace(/^\[|\]$/g, '') === 'localhost' ? '127.0.0.1' : u.hostname.replace(/^\[|\]$/g, ''),
      port: parseInt(u.port || (u.protocol === 'https:' ? '443' : '80'), 10),
    };
  } catch (_) {
    return null;
  }
}

const binCache = new Map();
function binExists(bin) {
  if (!bin) return false;
  if (binCache.has(bin)) return binCache.get(bin);
  let ok = false;
  if (bin.includes('/')) {
    try { fs.accessSync(bin, fs.constants.X_OK); ok = true; } catch (_) { ok = false; }
  } else {
    for (const dir of (process.env.PATH || '').split(':')) {
      if (!dir) continue;
      try { fs.accessSync(`${dir}/${bin}`, fs.constants.X_OK); ok = true; break; } catch (_) {}
    }
  }
  binCache.set(bin, ok);
  return ok;
}

// Not cached: a CLI's auth file appears the moment you log in, and the picker
// should notice on its next poll rather than after a bridge restart.
function fileExists(p) {
  if (!p) return false;
  const abs = String(p).startsWith('~/') ? `${HOME}/${String(p).slice(2)}` : String(p);
  try { fs.accessSync(abs); return true; } catch (_) { return false; }
}

// Can this agent answer right now? The picker greys out the ones that can't and
// shows `reason`, so "nothing happens when I send" is never the failure mode.
async function agentStatus(a) {
  if (a.kind === 'openclaw')
    return binExists('openclaw')
      ? { ready: true, reason: '' }
      : { ready: false, reason: "the 'openclaw' CLI is not on PATH" };
  if (a.kind === 'claude-cli' || a.kind === 'cli') {
    const bin = a.bin || (a.kind === 'claude-cli' ? 'claude' : a.id);
    if (!binExists(bin)) return { ready: false, reason: `'${bin}' is not on PATH` };
    // Installed is not signed in. Codex without a login answers a turn with a
    // wall of 401 reconnect noise, so an agent may name the file its CLI writes
    // at login and be greyed out with the actual fix until that file exists.
    if (a.authFile && !fileExists(a.authFile) && !(a.apiKeyEnv && process.env[a.apiKeyEnv]))
      return { ready: false, reason: a.authHint || `${a.label || bin} is installed but not signed in` };
    return { ready: true, reason: '' };
  }
  const local = localEndpoint(a);
  if (local) {
    const up = await portOpen(local.host, local.port, 300);
    return up
      ? { ready: true, reason: '' }
      : { ready: false, reason: `nothing is listening on ${local.host}:${local.port}${a.hint ? '. ' + a.hint : ''}` };
  }
  if (!apiKeyFor(a))
    return {
      ready: false,
      reason: `no API key — set ${a.apiKeyEnv || 'a key'} in the environment, or add it to ${KEYS_FILE}`,
    };
  return { ready: true, reason: '' };
}

// Should this agent stay out of the picker entirely? The rule throughout is the
// difference between BROKEN and NOT YOURS. A thing you use that happens to be
// down is worth a greyed row saying how to start it; a thing you have never had
// is just noise, and the registry ships far more agents than any one person runs.
function hiddenFromPicker(a, st) {
  if (st.ready) return false;
  if (a.kind === 'openclaw') return false;
  // A CLI agent you have not installed. (Installed-but-signed-out still shows,
  // greyed, because "run `codex login`" is a thing you can act on.)
  if (a.kind === 'claude-cli' || a.kind === 'cli') {
    return !binExists(a.bin || (a.kind === 'claude-cli' ? 'claude' : a.id));
  }
  // A hosted agent with no key isn't broken, it's unconfigured.
  if (!localEndpoint(a)) return !apiKeyFor(a);
  // `optional` marks the long tail of local runtimes (GPT4All, KoboldCpp, …):
  // offered when their port is up or once you have actually chatted with them,
  // and otherwise invisible. The handful of headline local apps are not marked,
  // so they keep showing a greyed "start the server" row as before.
  return !!a.optional && chatStore.list(a.id).length === 0;
}

// Panel-safe projection: no base URLs, no keys, no CLI flags.
async function agentsPublic() {
  const list = agents();
  const out = [];
  for (const a of list) {
    const st = await agentStatus(a);
    if (hiddenFromPicker(a, st)) continue;
    out.push({
      id: a.id,
      label: a.label || a.id,
      accent: a.accent || '#cba6f7',
      icon: a.icon || '',
      default: !!a.default,
      kind: a.kind,
      model: a.model || '',
      ready: st.ready,
      reason: st.reason,
      // Capabilities the panel switches chrome on. `history`/`sessions` are true
      // for every agent (the JSONL store backs the non-OpenClaw ones), so the
      // drawer and the poll never need an agent-specific branch. `terminal` gates
      // the ↗ hand-off, `usage` the claudebar plan strip.
      caps: { history: true, sessions: true, terminal: !!a.terminal, usage: !!a.usage },
    });
  }
  return out;
}

// ---- JSONL chat store (every agent except OpenClaw) ------------------------
// One append-only .jsonl per conversation, plus a tiny .meta.json for adapter
// state (Claude Code's resumable session id). Append-only because a turn must
// never be able to truncate a transcript: a crashed write costs the last line,
// not the chat.
function safeSlug(s) {
  return String(s || '')
    .replace(/[^A-Za-z0-9._-]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 80);
}

// The panel passes opaque session keys. For non-OpenClaw agents they look like
// "<agentId>:<slug>" (and "<agentId>:flyout-<ts>" for a new chat, which IS a
// real session here — unlike OpenClaw, there is no shared brain to pin it to).
function storeSlug(agentId, key) {
  let s = String(key || '');
  if (s.startsWith(agentId + ':')) s = s.slice(agentId.length + 1);
  return safeSlug(s) || 'main';
}
function storeKey(agentId, slug) {
  return `${agentId}:${slug}`;
}

const chatStore = {
  dir(agentId) {
    return `${CHAT_STORE}/${safeSlug(agentId)}`;
  },
  file(agentId, slug) {
    return `${this.dir(agentId)}/${safeSlug(slug)}.jsonl`;
  },
  metaFile(agentId, slug) {
    return `${this.dir(agentId)}/${safeSlug(slug)}.meta.json`;
  },
  read(agentId, slug) {
    const out = [];
    let raw = '';
    try { raw = fs.readFileSync(this.file(agentId, slug), 'utf8'); } catch (_) { return out; }
    for (const line of raw.split('\n')) {
      const t = line.trim();
      if (!t) continue;
      let o;
      try { o = JSON.parse(t); } catch (_) { continue; }
      if (!o || (o.role !== 'user' && o.role !== 'assistant')) continue;
      const text = String(o.content || '');
      if (!text.trim()) continue;
      out.push({ role: o.role, content: text });
    }
    return out;
  },
  append(agentId, slug, rows) {
    try {
      fs.mkdirSync(this.dir(agentId), { recursive: true });
      fs.appendFileSync(
        this.file(agentId, slug),
        rows.map(r => JSON.stringify({ role: r.role, content: r.content, t: Date.now() })).join('\n') + '\n'
      );
    } catch (e) {
      console.error(`[bridge] could not write chat store: ${firstLine(e)}`);
    }
  },
  meta(agentId, slug) {
    return readJsonFile(this.metaFile(agentId, slug)) || {};
  },
  setMeta(agentId, slug, patch) {
    try {
      fs.mkdirSync(this.dir(agentId), { recursive: true });
      const next = { ...this.meta(agentId, slug), ...patch };
      fs.writeFileSync(this.metaFile(agentId, slug), JSON.stringify(next, null, 2));
    } catch (e) {
      console.error(`[bridge] could not write chat meta: ${firstLine(e)}`);
    }
  },
  // Drawer listing: newest first, titled from the first human line.
  list(agentId) {
    let names = [];
    try { names = fs.readdirSync(this.dir(agentId)); } catch (_) { return []; }
    const out = [];
    for (const n of names) {
      if (!n.endsWith('.jsonl')) continue;
      const slug = n.slice(0, -'.jsonl'.length);
      let updatedAt = 0;
      try { updatedAt = Math.floor(fs.statSync(`${this.dir(agentId)}/${n}`).mtimeMs); } catch (_) {}
      const msgs = this.read(agentId, slug);
      const firstUser = msgs.find(m => m.role === 'user');
      if (!firstUser && slug !== 'main') continue; // empty throwaway
      out.push({
        key: storeKey(agentId, slug),
        sessionId: slug,
        updatedAt,
        title: firstUser ? firstUser.content.replace(/\s+/g, ' ').slice(0, 60) : storeKey(agentId, slug),
      });
    }
    return out.sort((a, b) => b.updatedAt - a.updatedAt);
  },
};

// The ↗ button's command for one chat: the resume form once the adapter has a
// session to resume, otherwise a plain launch. '' means "this agent has no CLI",
// which is why the panel hides ↗ for e.g. LM Studio.
function terminalCmdFor(a, slug) {
  if (!a.terminal) return '';
  const meta = chatStore.meta(a.id, slug);
  if (meta.cliSession && a.terminalResumeCmd)
    return a.terminalResumeCmd.split('{cliSession}').join(meta.cliSession);
  return a.terminalCmd || '';
}

// ---- upstream HTTP (streaming) ---------------------------------------------
function joinUrl(base, tail) {
  return String(base || '').replace(/\/+$/, '') + tail;
}

// POST and hand back every response line as it arrives. Resolves when the
// upstream closes; rejects with the upstream's own error body on a non-2xx, so
// "model not loaded" reaches the chat bubble instead of a bare status code.
function streamPost({ url, headers, body, onLine, timeoutMs }) {
  return new Promise((resolve, reject) => {
    let u;
    try { u = new URL(url); } catch (e) { return reject(new Error(`bad base URL: ${url}`)); }
    const mod = u.protocol === 'https:' ? https : http;
    const req = mod.request(u, { method: 'POST', headers }, res => {
      res.setEncoding('utf8');
      if (res.statusCode < 200 || res.statusCode >= 300) {
        let err = '';
        res.on('data', d => { if (err.length < 8192) err += d; });
        res.on('end', () => {
          let detail = err.trim();
          try {
            const j = JSON.parse(detail);
            detail = (j.error && (j.error.message || j.error)) || j.message || detail;
          } catch (_) {}
          reject(new Error(`upstream ${res.statusCode}: ${String(detail).slice(0, 400) || '(no body)'}`));
        });
        return;
      }
      let buf = '';
      res.on('data', d => {
        buf += d;
        let nl;
        while ((nl = buf.indexOf('\n')) >= 0) {
          const line = buf.slice(0, nl);
          buf = buf.slice(nl + 1);
          try { onLine(line.trim()); } catch (_) {}
        }
      });
      res.on('end', () => {
        if (buf.trim()) { try { onLine(buf.trim()); } catch (_) {} }
        resolve();
      });
      res.on('error', reject);
    });
    req.on('error', e => reject(new Error(`could not reach the agent: ${firstLine(e)}`)));
    if (timeoutMs) req.setTimeout(timeoutMs, () => req.destroy(new Error('upstream timed out')));
    req.end(body);
  });
}

function getJson(url, headers, timeoutMs = 1500) {
  return new Promise((resolve, reject) => {
    let u;
    try { u = new URL(url); } catch (e) { return reject(e); }
    const mod = u.protocol === 'https:' ? https : http;
    const req = mod.request(u, { method: 'GET', headers }, res => {
      let b = '';
      res.setEncoding('utf8');
      res.on('data', d => { if (b.length < 1024 * 1024) b += d; });
      res.on('end', () => {
        try { resolve(JSON.parse(b)); } catch (e) { reject(e); }
      });
    });
    req.on('error', reject);
    req.setTimeout(timeoutMs, () => req.destroy(new Error('timeout')));
    req.end();
  });
}

// A local server serves whatever model the user happens to have loaded, so an
// empty `model` means "ask". Cached briefly: the answer changes only when the
// user swaps models in LM Studio / Ollama.
const modelCache = new Map();
async function resolveModel(a) {
  if (a.model) return a.model;
  const hit = modelCache.get(a.id);
  if (hit && Date.now() - hit.at < 60000) return hit.model;
  const headers = { Accept: 'application/json' };
  const key = apiKeyFor(a);
  if (key) headers.Authorization = 'Bearer ' + key;
  const j = await getJson(joinUrl(a.baseUrl, '/models'), headers).catch(() => null);
  const first = j && Array.isArray(j.data) && j.data.length ? j.data[0].id : '';
  if (!first)
    throw new Error(
      `no model is loaded${a.hint ? ` — ${a.hint}` : ''}. Set "model" for "${a.id}" in ${AGENTS_FILE} to pick one explicitly.`
    );
  modelCache.set(a.id, { at: Date.now(), model: first });
  return first;
}

// Reasoning ("thinking") arrives as many tiny deltas — "The user is asking", "me
// to reply", ",", … — and the activity line shows one status at a time, so
// emitting each delta on its own makes it flicker a word at a time and read as
// gibberish. Accumulate, and show the tail of the sentence so far.
function thoughtTicker() {
  let buf = '';
  return {
    push(text) {
      buf = (buf + ' ' + String(text || '')).replace(/\s+/g, ' ').trim();
      return '\u{1F4AD} ' + buf.slice(-160);
    },
    reset() { buf = ''; },
  };
}

// ---- adapters --------------------------------------------------------------
// Each returns the number of visible characters streamed, and reports progress
// through the same onEvent({kind:'content'|'status'}) contract the OpenClaw ACP
// path uses — so the SSE writer downstream is agent-agnostic.

async function runOpenAIChat(a, messages, onEvent) {
  const model = await resolveModel(a);
  const key = apiKeyFor(a);
  const headers = { 'Content-Type': 'application/json', Accept: 'text/event-stream', ...(a.headers || {}) };
  if (key) headers.Authorization = 'Bearer ' + key;
  const body = JSON.stringify({ model, messages, stream: true, ...(a.params || {}) });
  let streamed = 0;
  let plain = ''; // a server that ignored stream:true hands back one JSON object
  const think = thoughtTicker();

  await streamPost({
    url: joinUrl(a.baseUrl, '/chat/completions'),
    headers,
    body,
    timeoutMs: (parseInt(AGENT_TIMEOUT, 10) + 30) * 1000,
    onLine: line => {
      if (!line) return;
      if (!line.startsWith('data:')) {
        if (line.startsWith('{') || plain) plain += line;
        return;
      }
      const d = line.slice(5).trim();
      if (!d || d === '[DONE]') return;
      let j;
      try { j = JSON.parse(d); } catch (_) { return; }
      if (j.error) throw new Error(String((j.error && j.error.message) || j.error));
      const choice = (j.choices && j.choices[0]) || {};
      const delta = choice.delta || {};
      // Local reasoning models (Qwen/DeepSeek builds in LM Studio, Ollama) stream
      // their chain of thought in a side field. Show it as transient activity,
      // exactly like OpenClaw's thought chunks — never persist it.
      const reasoning = delta.reasoning_content || delta.reasoning;
      if (typeof reasoning === 'string' && reasoning.length)
        onEvent({ kind: 'status', text: think.push(reasoning) });
      if (typeof delta.content === 'string' && delta.content.length) {
        think.reset();
        streamed += delta.content.length;
        onEvent({ kind: 'content', text: delta.content });
      }
    },
  });

  if (!streamed && plain.trim()) {
    try {
      const j = JSON.parse(plain);
      const text = j.choices && j.choices[0] && j.choices[0].message ? j.choices[0].message.content || '' : '';
      if (text) {
        streamed += text.length;
        onEvent({ kind: 'content', text });
      }
    } catch (_) {}
  }
  return streamed;
}

async function runAnthropicChat(a, messages, onEvent) {
  const key = apiKeyFor(a);
  if (!key) throw new Error(`no API key for ${a.label} (set ${a.apiKeyEnv || 'a key'} or add it to ${KEYS_FILE})`);
  // The Messages API takes `system` out of band, not as a role.
  const system = messages.filter(m => m.role === 'system').map(m => m.content).join('\n\n');
  const convo = messages.filter(m => m.role === 'user' || m.role === 'assistant');
  const body = JSON.stringify({
    model: a.model || 'claude-sonnet-5',
    max_tokens: a.maxTokens || 8192,
    stream: true,
    ...(system ? { system } : {}),
    messages: convo,
    ...(a.params || {}),
  });
  let streamed = 0;
  const think = thoughtTicker();
  await streamPost({
    url: joinUrl(a.baseUrl || 'https://api.anthropic.com/v1', '/messages'),
    headers: {
      'Content-Type': 'application/json',
      Accept: 'text/event-stream',
      'x-api-key': key,
      'anthropic-version': a.anthropicVersion || '2023-06-01',
      ...(a.headers || {}),
    },
    body,
    timeoutMs: (parseInt(AGENT_TIMEOUT, 10) + 30) * 1000,
    onLine: line => {
      if (!line.startsWith('data:')) return;
      const d = line.slice(5).trim();
      if (!d) return;
      let j;
      try { j = JSON.parse(d); } catch (_) { return; }
      if (j.type === 'error') throw new Error(String((j.error && j.error.message) || 'upstream error'));
      if (j.type !== 'content_block_delta' || !j.delta) return;
      if (j.delta.type === 'text_delta' && typeof j.delta.text === 'string' && j.delta.text.length) {
        think.reset();
        streamed += j.delta.text.length;
        onEvent({ kind: 'content', text: j.delta.text });
      } else if (j.delta.type === 'thinking_delta' && j.delta.thinking) {
        onEvent({ kind: 'status', text: think.push(j.delta.thinking) });
      }
    },
  });
  return streamed;
}

// Claude Code, headless. `-p --output-format stream-json --include-partial-messages`
// emits NDJSON: `stream_event` frames carry token deltas, `assistant` frames carry
// whole messages (including tool_use), `result` closes the turn. We prefer the
// deltas and IGNORE the final assistant text when we already streamed it —
// otherwise every reply would render twice.
//
// Sessions are the CLI's own: we mint a uuid on the first turn (--session-id) and
// resume it afterwards (--resume), so the flyout and `claude --resume <id>` in a
// terminal are the same conversation.
// Claude Code writes non-fatal notices to stderr (e.g. "Ignoring 58
// permissions.allow entries from …"), so the FIRST stderr line is usually not the
// failure. Prefer the last line that isn't one of those notices.
function cliError(s) {
  const lines = String(s || '').split('\n').map(l => l.trim()).filter(Boolean);
  const real = lines.filter(l => !/^Ignoring \d+ /.test(l));
  return (real.length ? real[real.length - 1] : lines[lines.length - 1]) || '';
}

function runClaudeCli(a, ref, message, onEvent) {
  return new Promise((resolve, reject) => {
    const bin = a.bin || 'claude';
    const args = ['-p', '--output-format', 'stream-json', '--include-partial-messages', '--verbose'];
    if (ref.cliSession) args.push('--resume', ref.cliSession);
    else {
      ref.cliSession = randomUUID();
      ref.fresh = true;
      args.push('--session-id', ref.cliSession);
    }
    if (a.model) args.push('--model', a.model);
    if (a.permissionMode) args.push('--permission-mode', a.permissionMode);
    if (a.allowedTools) args.push('--allowed-tools', a.allowedTools);
    if (Array.isArray(a.extraArgs)) args.push(...a.extraArgs.map(String));
    // The prompt goes on STDIN, not argv. `--allowed-tools` (and several other
    // flags) are variadic, so a trailing positional prompt gets eaten as one more
    // tool name and the CLI then dies with "Input must be provided either through
    // stdin or as a prompt argument". Stdin also sidesteps ARG_MAX, which matters
    // because the panel folds attachment paths into the message.

    let settled = false;
    let streamed = 0;
    let sawDelta = false;
    const think = thoughtTicker();
    let resultText = '';
    let failed = '';
    let stderr = '';
    const child = spawn(bin, args, {
      cwd: a.cwd || HOME,
      stdio: ['pipe', 'pipe', 'pipe'],
      env: process.env,
    });
    const finish = (fn, arg) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { child.kill(); } catch (_) {}
      fn(arg);
    };
    child.stdin.on('error', () => {}); // a CLI that died early must not crash us
    try { child.stdin.end(message); } catch (_) {}
    const timer = setTimeout(
      () => finish(reject, new Error('Claude Code turn timed out')),
      (parseInt(AGENT_TIMEOUT, 10) + 30) * 1000
    );
    child.on('error', e => finish(reject, new Error(`could not start ${bin}: ${firstLine(e)}`)));
    child.stderr.on('data', d => { if (stderr.length < 8192) stderr += d.toString(); });

    let buf = '';
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', d => {
      buf += d;
      let nl;
      while ((nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        let o;
        try { o = JSON.parse(line); } catch (_) { continue; }

        if (o.type === 'stream_event' && o.event) {
          const e = o.event;
          if (e.type === 'content_block_delta' && e.delta) {
            if (e.delta.type === 'text_delta' && typeof e.delta.text === 'string' && e.delta.text.length) {
              sawDelta = true;
              think.reset();
              streamed += e.delta.text.length;
              onEvent({ kind: 'content', text: e.delta.text });
            } else if (e.delta.type === 'thinking_delta' && e.delta.thinking) {
              onEvent({ kind: 'status', text: think.push(e.delta.thinking) });
            }
          }
          continue;
        }
        if (o.type === 'assistant' && o.message) {
          if (o.error) failed = String(o.error);
          for (const blk of o.message.content || []) {
            if (blk.type === 'tool_use') {
              onEvent({ kind: 'status', text: '\u{2699} ' + String(blk.name || 'tool').slice(0, 120) });
            } else if (blk.type === 'text' && !sawDelta && blk.text) {
              streamed += blk.text.length;
              onEvent({ kind: 'content', text: blk.text });
            }
          }
          continue;
        }
        if (o.type === 'result') {
          resultText = typeof o.result === 'string' ? o.result : '';
          if (o.is_error) failed = resultText || failed || 'Claude Code reported an error';
          continue;
        }
      }
    });

    child.on('exit', code => {
      if (failed && !streamed) return finish(reject, new Error(failed));
      if (!streamed && resultText) {
        streamed += resultText.length;
        onEvent({ kind: 'content', text: resultText });
      }
      if (!streamed)
        return finish(reject, new Error(cliError(stderr) || `${bin} exited (${code}) without a reply`));
      finish(resolve, streamed);
    });
  });
}

// ---- generic coding-agent CLIs ---------------------------------------------
// Claude Code was the first of these, but Codex, opencode, Gemini CLI and Aider
// are the same animal: a headless one-shot invocation that takes a prompt and
// streams a reply. Only two things actually differ — argv, and how the CLI
// frames its output — so spawn/stdin/timeout/exit live once in `runGenericCli`
// and each CLI contributes a short line-parser chosen by `a.stream`.
//
// A parser is fed already-parsed JSON objects (one per stdout line) and reports
// through the same onEvent contract as every other adapter. It may also set
// `ref.cliSession` (so the next turn resumes this conversation, and ↗ hands the
// same thread to a terminal) and `ref.failed` (a message to surface if the turn
// produces no visible text).

function stripAnsi(s) {
  // Plain-text CLIs still decorate a pipe. Order matters: the carriage-return
  // pass runs first so that a spinner frame is dropped together with the colour
  // codes inside it. (A redraw split across two writes can leave one frame
  // behind — harmless, and much rarer than the whole-line case.)
  return String(s)
    .replace(/[^\n\r]*\r(?!\n)/g, '') // a line that got redrawn over: keep only the last take
    .replace(/\x1b\][\s\S]*?(?:\x07|\x1b\\)/g, '') // OSC (hyperlinks, title sets)
    .replace(/\x1b\[[0-9;?]*[ -\/]*[@-~]/g, ''); // CSI (colour, cursor, erase)
}

// Most of these CLIs re-emit a block with its text grown rather than sending
// deltas, so every parser funnels text through here: emit only what is new for
// a given block id, and never re-emit a prefix already on screen.
function incrementalEmitter(emit) {
  const sent = new Map();
  return (id, full) => {
    const key = String(id || '_');
    const text = String(full || '');
    const prev = sent.get(key) || 0;
    if (text.length <= prev) return;
    sent.set(key, text.length);
    emit(text.slice(prev));
  };
}

const CLI_PARSERS = {
  // Codex CLI: `codex exec --json`. Events are {type:"item.started|updated|
  // completed", item:{id,type,...}} around a {type:"thread.started",thread_id}.
  codex(onEvent, ref, emit) {
    const think = thoughtTicker();
    const push = incrementalEmitter(emit);
    const announced = new Set();
    return o => {
      if (o.type === 'thread.started' && o.thread_id) { ref.cliSession = String(o.thread_id); return; }
      // Codex retries transport errors ("Reconnecting... 2/5") as `error` events
      // and keeps going, so these are only ever surfaced if the turn ends mute.
      if (o.type === 'error' && o.message) { ref.failed = String(o.message); return; }
      if (o.type === 'turn.failed') { ref.failed = (o.error && o.error.message) || 'the turn failed'; return; }
      const it = o.item;
      if (!it || !String(o.type || '').startsWith('item.')) return;
      if (it.type === 'assistant_message') { think.reset(); push(it.id, it.text); }
      else if (it.type === 'reasoning' && it.text) onEvent({ kind: 'status', text: think.push(it.text) });
      else if (it.type === 'error' && it.message) ref.failed = String(it.message);
      else if (o.type === 'item.started' && it.type) {
        const what = it.type === 'command_execution' ? String(it.command || 'command') : String(it.type);
        const tag = it.id + ':' + what;
        if (!announced.has(tag)) { announced.add(tag); onEvent({ kind: 'status', text: '\u{2699} ' + what.slice(0, 120) }); }
      }
    };
  },

  // opencode: `opencode run --format json`. Every line carries sessionID and a
  // `part`; text parts arrive whole rather than token-by-token, so the reply
  // lands in one go after the status ticker has been running.
  opencode(onEvent, ref, emit) {
    const think = thoughtTicker();
    const push = incrementalEmitter(emit);
    const announced = new Set();
    return o => {
      if (o.sessionID && !ref.cliSession) ref.cliSession = String(o.sessionID);
      if (o.type === 'error') { ref.failed = String((o.error && (o.error.message || o.error.name)) || o.message || 'opencode reported an error'); return; }
      const p = o.part;
      if (!p) return;
      if (p.type === 'text' && typeof p.text === 'string') { think.reset(); push(p.id, p.text); }
      else if (p.type === 'reasoning' && p.text) onEvent({ kind: 'status', text: think.push(p.text) });
      else if (p.type === 'tool') {
        const name = String(p.tool || 'tool');
        if (!announced.has(p.id)) { announced.add(p.id); onEvent({ kind: 'status', text: '\u{2699} ' + name.slice(0, 120) }); }
      }
    };
  },
};

function runGenericCli(a, ref, message, onEvent) {
  return new Promise((resolve, reject) => {
    const bin = a.bin || a.id;
    const resuming = !!(ref.cliSession && Array.isArray(a.resumeArgs) && a.resumeArgs.length);
    if (!ref.cliSession) ref.fresh = true;
    const args = [];
    let promptInArgv = false;
    for (const raw of resuming ? a.resumeArgs : a.args || []) {
      let s = String(raw).split('{session}').join(ref.cliSession || '');
      // `{prompt}` means this CLI wants the prompt as an argument (Aider's
      // --message, Gemini's -p). Without it the prompt goes on stdin, which is
      // both safer around variadic flags and immune to ARG_MAX.
      if (s.includes('{prompt}')) { s = s.split('{prompt}').join(message); promptInArgv = true; }
      args.push(s);
    }
    if (Array.isArray(a.extraArgs)) args.push(...a.extraArgs.map(String));

    let settled = false;
    let streamed = 0;
    let stderr = '';
    const emit = text => { streamed += text.length; onEvent({ kind: 'content', text }); };
    const parse = CLI_PARSERS[a.stream] ? CLI_PARSERS[a.stream](onEvent, ref, emit) : null;

    const child = spawn(bin, args, {
      cwd: a.cwd || HOME,
      stdio: ['pipe', 'pipe', 'pipe'],
      // Force plain output: these CLIs otherwise decorate a pipe with colour and
      // spinner frames that would land verbatim in the chat bubble.
      env: { ...process.env, NO_COLOR: '1', TERM: 'dumb', CI: '1', ...(a.env || {}) },
    });
    const finish = (fn, arg) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { child.kill(); } catch (_) {}
      fn(arg);
    };
    child.stdin.on('error', () => {});
    try { child.stdin.end(promptInArgv ? '' : message); } catch (_) {}
    const timer = setTimeout(
      () => finish(reject, new Error(`${a.label || bin} timed out`)),
      (parseInt(AGENT_TIMEOUT, 10) + 30) * 1000
    );
    child.on('error', e => finish(reject, new Error(`could not start ${bin}: ${firstLine(e)}`)));
    child.stderr.on('data', d => { if (stderr.length < 8192) stderr += d.toString(); });

    let buf = '';
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', d => {
      if (!parse) return emit(stripAnsi(d)); // plain-text CLI: pass it through
      buf += d;
      let nl;
      while ((nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line || line[0] !== '{') continue; // these CLIs interleave plain log lines
        let o;
        try { o = JSON.parse(line); } catch (_) { continue; }
        try { parse(o); } catch (e) { console.error(`[bridge] ${a.id} parser: ${firstLine(e)}`); }
      }
    });

    child.on('exit', code => {
      if (ref.failed && !streamed) return finish(reject, new Error(ref.failed));
      if (!streamed)
        return finish(reject, new Error(cliError(stderr) || `${bin} exited (${code}) without a reply`));
      finish(resolve, streamed);
    });
  });
}

// ---- HTTP helpers ----------------------------------------------------------

function sendJson(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, { 'Content-Type': 'application/json' });
  res.end(body);
}

// Reason string when a request must be refused (see ALLOWED_HOSTS), else null.
function loopbackViolation(req) {
  if (req.headers.origin) return 'cross-origin denied';
  if (!ALLOWED_HOSTS.has(String(req.headers.host || '').toLowerCase())) return 'bad host';
  return null;
}

// Header values are attacker-controlled; keep them out of the log verbatim.
function logSafe(v) {
  return String(v || '-').replace(/[^\x20-\x7e]/g, '?').slice(0, 100);
}

function sseChunk(res, content, model) {
  res.write('data: ' + JSON.stringify({
    id: 'chatcmpl-' + (model || MODEL_ID),
    object: 'chat.completion.chunk',
    model: model || MODEL_ID,
    choices: [{ index: 0, delta: { content }, finish_reason: null }],
  }) + '\n\n');
}

// Transient tool/thinking activity in a non-standard `delta.status` field.
// Generic OpenAI clients ignore it harmlessly; the sidebar renders it live.
function sseStatus(res, status, model) {
  res.write('data: ' + JSON.stringify({
    id: 'chatcmpl-' + (model || MODEL_ID),
    object: 'chat.completion.chunk',
    model: model || MODEL_ID,
    choices: [{ index: 0, delta: { status }, finish_reason: null }],
  }) + '\n\n');
}

// ---- turn handlers (one per agent family) ----------------------------------

// The OpenClaw path, unchanged in behaviour: ensure the gateway is up, stream via
// ACP, fall back to the one-shot CLI. Lifted into a function so the route can
// dispatch on agent kind without this logic drifting.
async function openclawTurn(res, parsed, msg) {
  let sessionKey = DEFAULT_SESSION;
  if (parsed.session && typeof parsed.session === 'string') sessionKey = parsed.session;
  // Continuity pin: the client mints a throwaway `agent:main:flyout-<ts>`
  // session on (re)launch, which would orphan the running conversation onto
  // a fresh key with no history. Coerce those ephemeral keys back to the
  // stable default so the flyout is one continuous brain. Deliberate drawer
  // switches to *named* sessions are still honoured.
  if (/^agent:main:flyout-\d+$/.test(sessionKey)) {
    if (sessionKey !== DEFAULT_SESSION)
      console.error(`[bridge] pinned ephemeral ${sessionKey} -> ${DEFAULT_SESSION}`);
    sessionKey = DEFAULT_SESSION;
  }

  let streamedAny = false;
  // bring OpenClaw up before attempting a turn, if needed
  if (AUTOSTART_GATEWAY) {
    const up = await ensureGatewayUp(() => sseStatus(res, '⚙ starting OpenClaw…'));
    if (!up) {
      sseChunk(res, "**Bridge**: the OpenClaw gateway isn't running and could not be started automatically. Start it with `systemctl --user start openclaw-gateway` and try again.");
      return;
    }
  }
  try {
    if (STREAM_ENABLED) {
      const n = await runAgentStreaming(msg, sessionKey, ev => {
        if (ev.kind === 'content') {
          streamedAny = true;
          sseChunk(res, ev.text);
        } else {
          sseStatus(res, ev.text);
        }
      });
      if (!n) throw new Error('acp produced no output'); // fall back to one-shot
    } else {
      throw new Error('streaming disabled'); // jump straight to one-shot
    }
  } catch (streamErr) {
    if (streamedAny) {
      // Partial stream then failure — can't safely restart without duplicating
      // text. End the turn; the reply so far is already delivered.
      console.error('[bridge] stream failed after partial output:', firstLine(streamErr));
      if (TRANSIENT_RE.test(streamErr && streamErr.message ? streamErr.message : ''))
        sseChunk(res, '\n\n_(connection interrupted — reply may be incomplete)_');
    } else {
      // Nothing streamed yet: fall back to the one-shot path (with retry).
      console.error('[bridge] streaming path yielded nothing, falling back to one-shot:', firstLine(streamErr));
      try {
        const reply = await runAgentResilient(msg, sessionKey);
        const parts = reply.match(/\S+\s*/g) || [reply];
        for (const p of parts) sseChunk(res, p);
      } catch (e) {
        console.error('[bridge] one-shot turn failed:', firstLine(e));
        const emsg = e && e.message ? e.message : '';
        const claim = /turn claim|active run|already has an active/i.test(emsg);
        const transient = TRANSIENT_RE.test(emsg);
        sseChunk(res, claim
          ? '**Bridge**: the main agent is still finishing its previous turn, so this message could not start yet. Please send it again in a moment.'
          : transient
            ? '**Bridge**: the gateway was busy or restarting and the turn was interrupted — try again in a moment.'
            : '**Bridge error**: ' + e.message);
      }
    }
  }
}

// Every other agent. These have no transcript database, so THIS function owns
// the conversation: it replays the stored tail as context (except for Claude
// Code, which resumes its own session), streams the reply out, and appends the
// turn to the JSONL store so /history and the drawer see it.
async function externalTurn(res, a, parsed, msg) {
  const slug = storeSlug(a.id, parsed.session);
  const model = a.id;

  const st = await agentStatus(a);
  if (!st.ready) {
    sseChunk(res, `**${a.label}** isn't reachable — ${st.reason}`, model);
    chatStore.append(a.id, slug, [{ role: 'user', content: msg }]);
    return;
  }

  let streamedAny = false;
  let reply = '';
  const onEvent = ev => {
    if (ev.kind === 'content') {
      streamedAny = true;
      reply += ev.text;
      sseChunk(res, ev.text, model);
    } else {
      sseStatus(res, ev.text, model);
    }
  };

  try {
    if (a.kind === 'claude-cli' || a.kind === 'cli') {
      // These agents remember the conversation themselves; we only carry the id.
      const run = a.kind === 'claude-cli' ? runClaudeCli : runGenericCli;
      const meta = chatStore.meta(a.id, slug);
      const ref = { cliSession: meta.cliSession || '', fresh: false, failed: '' };
      try {
        await run(a, ref, msg, onEvent);
      } catch (e) {
        const emsg = (e && e.message) || '';
        // A resumable session can be gone (history pruned, store moved). Start a
        // fresh one once rather than dead-ending the chat on every later turn.
        if (ref.cliSession && !ref.fresh && !streamedAny && /no conversation|not found|no such|unknown|resume|session|thread/i.test(emsg)) {
          console.error(`[bridge] ${a.id} resume failed (${firstLine(e)}) — starting a fresh CLI session`);
          const ref2 = { cliSession: '', fresh: false, failed: '' };
          await run(a, ref2, msg, onEvent);
          ref.cliSession = ref2.cliSession;
        } else {
          throw e;
        }
      }
      if (ref.cliSession && ref.cliSession !== meta.cliSession)
        chatStore.setMeta(a.id, slug, { cliSession: ref.cliSession });
    } else {
      // Stateless HTTP agents: replay the tail of the stored conversation, else
      // every turn would arrive with no memory of the last one.
      const tail = chatStore.read(a.id, slug).slice(-Math.max(2, CONTEXT_MESSAGES));
      const messages = [];
      if (a.system) messages.push({ role: 'system', content: a.system });
      messages.push(...tail, { role: 'user', content: msg });
      if (a.kind === 'anthropic') await runAnthropicChat(a, messages, onEvent);
      else await runOpenAIChat(a, messages, onEvent);
    }
  } catch (e) {
    console.error(`[bridge] ${a.id} turn failed: ${firstLine(e)}`);
    if (streamedAny) sseChunk(res, `\n\n_(interrupted — ${firstLine(e)})_`, model);
    else sseChunk(res, `**${a.label} error**: ${firstLine(e)}`, model);
  }

  // Persist the user's message either way: the panel shows it optimistically, and
  // a failed turn that vanished from /history would look like the message was
  // never sent.
  const rows = [{ role: 'user', content: msg }];
  if (reply.trim()) rows.push({ role: 'assistant', content: reply });
  chatStore.append(a.id, slug, rows);
}

// ---- server ----------------------------------------------------------------

const server = http.createServer((req, res) => {
  const denied = loopbackViolation(req);
  if (denied) {
    console.error(
      `[bridge] refused ${logSafe(req.method)} (${denied}; ` +
        `origin=${logSafe(req.headers.origin)} host=${logSafe(req.headers.host)})`
    );
    return sendJson(res, 403, { error: { message: denied } });
  }

  const url = new URL(req.url, `http://${HOST}:${PORT}`);
  const path = url.pathname;

  // One synthetic model per agent, so a generic OpenAI client can pick a bot by
  // name (`{"model":"lmstudio"}`) with no knowledge of this bridge.
  if (req.method === 'GET' && path.startsWith('/v1/models')) {
    return sendJson(res, 200, {
      object: 'list',
      data: agents().map(a => ({ id: a.id, object: 'model', owned_by: 'openclaw-flyout' })),
    });
  }

  // --- the agent picker's menu (display-only; no URLs, no keys) ---
  if (req.method === 'GET' && path === '/agents') {
    agentsPublic()
      .then(list => sendJson(res, 200, { agents: list, default: defaultAgent().id }))
      .catch(e => sendJson(res, 500, { error: { message: firstLine(e) } }));
    return;
  }

  // --- recent-chats list ---
  if (req.method === 'GET' && path === '/sessions') {
    const agent = resolveAgent(url.searchParams.get('agent'));
    if (agent.kind !== 'openclaw') return sendJson(res, 200, { agent: agent.id, sessions: chatStore.list(agent.id) });
    sessionIndex().then(sessions => {
      const list = sessions
        .filter(s => isChatSession(s.key))
        .map(s => ({
          key: s.key,
          updatedAt: s.updatedAt || 0,
          sessionId: s.sessionId,
          title: titleFor(s.sessionId),
        }))
        // A real chat has a human-authored title. title === null means the
        // session held only bootstrap/harness preamble — a throwaway probe;
        // drop it. The always-real default session is kept even if empty.
        .filter(s => s.title || s.key === DEFAULT_SESSION)
        .map(s => ({ ...s, title: s.title || s.key }))
        .sort((a, b) => b.updatedAt - a.updatedAt);
      sendJson(res, 200, { sessions: list });
    });
    return;
  }

  // --- transcript for one session ---
  if (req.method === 'GET' && path === '/history') {
    const agent = resolveAgent(url.searchParams.get('agent'));
    if (agent.kind !== 'openclaw') {
      const slug = storeSlug(agent.id, url.searchParams.get('session'));
      return sendJson(res, 200, {
        agent: agent.id,
        session: storeKey(agent.id, slug),
        messages: chatStore.read(agent.id, slug),
        // The ↗ hand-off command for THIS chat. Resolved here because only the
        // bridge knows the adapter's session id — the panel just runs it.
        terminalCmd: terminalCmdFor(agent, slug),
      });
    }
    const key = url.searchParams.get('session') || DEFAULT_SESSION;
    sessionIndex().then(sessions => {
      const s = sessions.find(x => x.key === key);
      if (!s) return sendJson(res, 200, { session: key, messages: [] });
      sendJson(res, 200, { session: key, messages: parseTranscript(transcriptRaw(s.sessionId)) });
    });
    return;
  }

  // --- chat turn ---
  if (req.method === 'POST' && path.startsWith('/v1/chat/completions')) {
    let body = '';
    req.on('data', c => {
      body += c;
      if (body.length > 16 * 1024 * 1024) req.destroy();
    });
    req.on('end', async () => {
      let parsed = {};
      try { parsed = JSON.parse(body) || {}; } catch (_) { parsed = {}; }
      const msg = lastUserMessage(parsed.messages);
      // Which bot answers. `agent` is the flyout's field; `model` is the standard
      // OpenAI one, so a generic client can choose with no bridge-specific body.
      const agent = resolveAgent(parsed.agent || parsed.model);
      if (!msg) return sendJson(res, 400, { error: { message: 'No user message' } });

      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Cache-Control': 'no-cache',
        Connection: 'keep-alive',
      });
      try {
        if (agent.kind === 'openclaw') await openclawTurn(res, parsed, msg);
        else await externalTurn(res, agent, parsed, msg);
      } catch (e) {
        // Belt-and-braces: a handler that throws must still close the stream, or
        // the panel's curl hangs until its timeout with a half-rendered bubble.
        console.error(`[bridge] unhandled turn failure (${agent.id}): ${firstLine(e)}`);
        sseChunk(res, `**Bridge error**: ${firstLine(e)}`, agent.id);
      }
      res.write('data: [DONE]\n\n');
      res.end();
    });
    return;
  }

  sendJson(res, 404, { error: { message: 'Not found' } });
});

server.listen(PORT, HOST, () => {
  const ids = agents().map(a => (a.default ? a.id + '*' : a.id)).join(', ');
  console.log(
    `openclaw-ai-bridge listening on http://${HOST}:${PORT} ` +
      `(chat -> default session ${DEFAULT_SESSION}; +/agents +/sessions +/history)`
  );
  console.log(`[bridge] agents: ${ids}  (* = default; config: ${AGENTS_FILE})`);
});
