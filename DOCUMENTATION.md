# OpenClaw flyout — architecture & design notes

This is the "why", not just the "what". The flyout is small but several parts are
counter-intuitive because they work around real behaviour of the OpenClaw gateway,
the SQLite session store, and Quickshell's layer-shell. Those notes are recorded
here so they survive.

---

## 1. Shape

Two processes, one clean HTTP contract between them:

```
┌─────────────────────────┐        HTTP (127.0.0.1:8787)        ┌──────────────────────┐
│  Quickshell panel        │  ── GET  /history/version?…  ────▶ │  openclaw-ai-bridge  │
│  (shell.qml)             │  ── GET  /history?session=…  ────▶ │  (Node)              │
│  view + input + IPC      │  ── GET  /sessions           ────▶ │  data + turn exec    │
│                          │  ── POST /v1/chat/completions ───▶ │                      │
└─────────────────────────┘  ◀──  SSE stream  ────────────────  └──────────┬───────────┘
                                                                            │
                                              openclaw acp / openclaw agent │  sqlite3 -readonly
                                              openclaw sessions list --json │
                                                                            ▼
                                                              OpenClaw gateway + session DB
```

- **The bridge is the only thing that knows about OpenClaw.** It shells out to the
  `openclaw` CLI for turns and session listing, and reads the transcript store
  directly. The panel knows *nothing* about OpenClaw internals — only the three
  endpoints. That boundary is deliberate: the panel is replaceable (any
  OpenAI-compatible client works), and the OpenClaw-specific quirks live in one file.
- **Content cleaning is done once, in the bridge.** `parseTranscript()` strips the
  `[Working directory: …]` banner and drops pure-machinery rows (`NO_REPLY`,
  harness preamble) *server-side*, so `/history` returns display-ready messages and
  the panel's `loadHistory()` is a thin append. There is intentionally **no** second
  filter in the QML to drift out of sync. (An earlier version cleaned in both places;
  consolidating to the bridge removed that duplication.)

## 2. The bridge API

### `POST /v1/chat/completions`  (OpenAI-compatible, streaming)
Body: standard OpenAI chat payload, plus an optional `"session": "<key>"` and an
optional `"agent": "<id>"` — which bot answers (default `openclaw`; see §13).
Response: `text/event-stream` of `chat.completion.chunk` deltas.

Two delta shapes are emitted:
- `delta.content` — real assistant text. Standard; every OpenAI client renders it.
- `delta.status` — **non-standard**: transient tool/thinking activity (e.g.
  "⚙ Read", "💭 considering…"). Generic clients ignore the unknown field
  harmlessly; the flyout shows it on a live activity line and never persists it.

Turn execution tries **`openclaw acp`** first (true token-by-token streaming over
JSON-RPC on stdio). If ACP produces nothing or fails *before any text streamed*, it
falls back to the one-shot **`openclaw agent --json`** path (with a retry on
transient errors — see below). If text already streamed and *then* the connection broke,
the turn ends where it is — restarting would duplicate text.

### Retry budgets

A failed turn is retried on two quite different budgets, because two quite different
things go wrong:

| cause | budget | why |
|---|---|---|
| **claim collision** — the gateway reports "already has an active turn claim" | `100 x 3s` ≈ 5 min | Not a failure. The flyout shares its gateway session with the main agent, so a message sent mid-turn is refused until that turn ends. It must be *waited out*: the old shared 16s budget was shorter than a normal agent turn, so an ordinary queued message exhausted its retries and surfaced "(no reply)". |
| any other transient — gateway restart, failover, `ECONNREFUSED`, OOM kill | `8 x 2s` = 16s | A genuine blip that either clears in seconds or is not going to. Waiting 5 minutes on one helps nobody. |

Both are env-overridable (`OPENCLAW_BRIDGE_CLAIM_RETRIES` / `_CLAIM_DELAY_MS`,
`OPENCLAW_BRIDGE_RETRIES` / `_RETRY_DELAY_MS`). Exhausting the claim budget means the
session is genuinely stuck rather than busy, so that message says so and points at
`systemctl --user restart openclaw-gateway` instead of suggesting a resend.

### `GET /sessions`
Returns real, user-facing chats (newest first) for the recent-chats drawer.
Internal/derived sessions (cron jobs + their runs, `flyout-<ts>` throwaways,
probe/test keys) are filtered out by `isChatSession()`. A session whose only
content is bootstrap/harness preamble has a `null` title and is dropped too — the
default flyout session is the one exception (always kept).

**Drawer title flags.** A title can carry a prefix when one topic dominates the
transcript, so the chat about that topic stays findable in a long drawer. The
tokens that identify it are personal — a matter reference, a firm, a person's
name — so they are **config, not source**, and this repo ships none:

```
<config root>/openclaw-flyout/title-flags.json   # private; never in the repo
{ "flags": [ { "prefix": "⚖", "threshold": 100, "tokens": ["…", "…"] } ] }
```

The config root is the one **your session** resolves — `./install.sh --where`
prints it, and it is not necessarily `~/.config`. `install.sh` pins whatever it
resolved into the bridge's unit as `OPENCLAW_FLYOUT_CONFIG_DIR`, so the service
reads the file the installer wrote instead of guessing from its own
environment. That distinction is load-bearing: the bridge's fallback is
`$XDG_CONFIG_HOME`, and a service started at login does not have it — the user
manager comes up before the compositor imports it. Without the pin the flags
silently do nothing after every reboot, which is how they went five weeks
without being read once (JAN-60). To relocate the file deliberately, override
`OPENCLAW_FLYOUT_CONFIG_DIR` in a unit drop-in.

`config/title-flags.json.example` documents every field and is the empty default
`install.sh` seeds. `loadTitleFlags()` reads the file **once at startup** — restart
the bridge after editing it. `titleFor()` applies the first flag whose tokens hit
`threshold` times across the whole transcript; that count is what stops a single
passing mention in an unrelated chat from branding the whole session. Tokens are
matched **literally** and case-insensitively, not as regexes, so nothing needs
escaping and a malformed entry is skipped with a warning rather than taking the
bridge down. The startup line reports a count and the path only: logging the
tokens would put them straight back into journald, which is the same mistake as
having them in the source.

`titleFor()` is **cached on `(sessionId, updatedAt)`** and reads only the first
`OPENCLAW_BRIDGE_TITLE_HEAD_ROWS` (40) transcript rows — a title comes from the
first human message, so reading past it is waste. A *configured flag* is the one
exception: "does this topic dominate?" is a whole-transcript question, so a flag
costs one full read — on a cache miss only, and never on the `/history` path.

### `GET /history?session=<key>[&limit=N]`
Returns `{ session, version, limit, messages: [{role, content}, …] }`, already
cleaned (see §1).

`limit` is the number of **newest** messages to return, default 200 (`limit=0` or
`limit=all` for the whole transcript, capped at 5000). It is a window, not a page:
there is no offset, because the panel only ever shows the recent end. On a real
store this is the difference between a 3.45 MB response and a ~300 KB one.

`version` is the session's highest transcript `seq`, read in the *same* `sqlite3`
invocation as the rows, so it can never disagree with the messages beside it.

### `GET /history/version?session=<key>[&agent=<id>]`
Returns `{ session, version }` and nothing else — 49 bytes, one indexed query
(`MAX(seq)` over the `(session_id, seq)` primary key), no CLI spawn. This is what
makes the panel's poll conditional; see §4. An unresolvable key is `version: -1`,
not an error: a chat with no transcript yet is a normal state.

For a store-backed agent (§13) the version is the chat file's **byte length**:
the store is append-only, so it only ever grows, and one `stat()` answers the
same question the `MAX(seq)` query does. Same contract, same `-1`, so the
panel's poll needs no per-agent branch.

### Caching

`openclaw sessions list --json` is the only way to map a session *key* to the
`sessionId` the transcript table is keyed by, and it costs **~2.1 s** because it
boots a whole CLI. Calling it per request is what made `/history` and `/sessions`
cost ~2.3–2.6 s each.

It is cached **stale-while-revalidate**, not with a plain TTL: a plain TTL still
hands one poll tick in every TTL the full 2.1 s bill. A caller gets whatever is
cached, immediately; a stale cache schedules a refresh in the background for the
next caller. Only two things ever wait for the CLI — the first request after
startup (nothing to serve yet), and a lookup for a key that is *not in* the cache
(a chat created seconds ago), which is rate-limited to one spawn per
`OPENCLAW_BRIDGE_INDEX_MISS_MS` so an always-absent key can't re-spawn it per
poll. `GET /sessions?fresh=1` opts into waiting.

| env var | default | what |
|---|---|---|
| `OPENCLAW_BRIDGE_HISTORY_LIMIT` | `200` | `/history` messages when `limit` is unset |
| `OPENCLAW_BRIDGE_INDEX_TTL_MS` | `30000` | age at which the session index refreshes behind you |
| `OPENCLAW_BRIDGE_INDEX_MISS_MS` | `3000` | min gap between CLI spawns for an unknown key |
| `OPENCLAW_BRIDGE_TITLE_HEAD_ROWS` | `40` | transcript rows read for a drawer title |

Every transcript read is `execFile`, never `execFileSync`. The bridge carries
in-flight SSE streams; a synchronous read blocks the event loop, and therefore the
stream, for as long as it takes.

### `GET /agents`
The bot picker's menu — see §13. Returns one row per agent with `label`, `accent`,
`icon`, `caps` and live `ready`/`reason`, and **nothing else**: no base URLs, no API
keys, no CLI flags. `/sessions`, `/history` and the chat POST all take an optional
`agent` id (default `openclaw`; the standard OpenAI `model` field works too), which
is the only thing the panel had to learn.

## 3. Session continuity — the "it forgot what we were talking about" fix

The panel mints a throwaway `agent:main:flyout-<timestamp>` key when you start a
"new chat" or on some (re)launch paths. If the bridge honoured that key verbatim,
each relaunch would strand the running conversation on a fresh, empty session.

So the bridge **pins** any `agent:main:flyout-<digits>` key back to the stable
default (`agent:main:ai-flyout`) for chat turns. Deliberate switches to *named*
sessions from the drawer are still honoured — only the ephemeral pattern is coerced.
The panel mirrors the same "is this a real chat key?" test in `isChatKey()` so it
never *persists* a throwaway/probe key as the last-open session (which would reopen blank).

## 4. History is polled, not pushed — the "my replies never showed up" fix

**The gateway writes a completed turn to the SQLite store only when the turn
finishes — and replies routinely take a minute or two.** The store has no change
notification. So the flyout **polls** every few seconds while the panel is shown
(`refreshTimer`, `running: root.shown`). A reply that lands two minutes after you
sent it appears within one poll interval.

### What a tick costs

A tick is **conditional**. `pollHistory()` asks `/history/version` first and only
fetches a transcript body when that number moved. At rest, that 49-byte probe is
the entire cost of a tick.

This used to be an unbounded `GET /history` every 3 s. Measured on a real store
(2601 messages), each tick was **3.45 MB and ~2.3 s**, spawning both the
`openclaw` CLI and `sqlite3`, with the whole 3.4 MB re-parsed in the QML render
thread and diffed against a 2601-row `ListModel` — while a 2.3 s response raced a
3 s timer. An earlier version of this section claimed a tick cost "one small
`sqlite3 -readonly` read"; it did not, and the flash / scroll-snap-back /
"repeated chunks" work-arounds in `loadHistory()` were mostly fighting that.

| | before | after |
|---|---|---|
| tick at rest | 3.45 MB, ~2.3 s | 49 B, ~10 ms |
| tick with a new turn | 3.45 MB, ~2.3 s | ~300 KB, ~30 ms |
| `GET /sessions` | 2.3–2.6 s | ~1 ms warm |
| process spawns per tick | 2 | 1 (`sqlite3`), 0 CLI |

The read is still `-readonly`, so it can never block or corrupt a concurrent
gateway write.

### Guards

- **In-flight guard.** `loadHistory()` and the version probe each refuse to start
  while their own request is outstanding. At 2.3 s per request against a 3 s timer
  the old code already nearly overlapped itself. A request that never completes
  goes stale after 20 s so a killed bridge can't wedge the poll permanently.
- **`root.busy`.** The poll pauses while a turn streams: the store lacks the
  in-progress reply (written only on completion), and the version must *not* be
  recorded from a body fetched mid-turn, or the poll would stop looking for the
  very turn it's waiting on. `settleTimer` holds it off for a few seconds
  afterwards so the finished reply has flushed before the next diff.
- **Version is per session.** `switchSession()`, `newChat()`, the `lock` and
  `clear` IPC calls all reset it, so the next tick always fetches a body rather
  than trusting a number that belonged to a different chat.

### Reconciling a *window*

Because `/history` now returns the newest 200 messages rather than everything,
`reconcileHistory()` is **tail-anchored**, not prefix-anchored: once a chat is
longer than the window, the window no longer starts where the model does, and
prefix diffing would simply stop updating. It finds the offset at which the window
lines up with the model's tail (longest overlap wins) and then:

- window sits inside the model, nothing past it → **no change**. This is what
  protects your just-typed prompt and the streamed reply from being cleared while
  the store is still behind.
- window lines up and extends past it → **append the tail only**, which leaves
  scroll position untouched. A `clear()`+refill on every poll is what used to snap
  you back to the bottom when you scrolled up.
- nothing lines up → history genuinely diverged (session switch, an edit rewrote
  it) → **rebuild**.
- an empty window is a **no-op**, so a transient bridge failure can't blank a
  conversation.

`test/reconcile.test.js` covers these; it mirrors the QML function, so keep the
two in sync. Run them with `make check`.

## 5. Scroll-to-bottom — the "it opened at the top" fix

`loadHistory()` appends the whole transcript in a tight loop, so a single
`positionViewAtEnd()` on `onCountChanged` runs *before* the variable-height Markdown
bubbles have computed their final heights → it lands near the top. The list keeps a
`stickToBottom` flag and re-asserts the position on every `onContentHeightChanged`
(as delegates finish laying out) until it's genuinely at the end. `onMovementEnded`
clears the flag if you've scrolled up, so it respects manual scrolling.

## 6. IPC

```sh
qs -c openclaw-sidebar ipc call sidebar <cmd>
```

| cmd | effect |
|-----|--------|
| `toggle` | show/hide |
| `show` | show (and reload the current chat, catching a just-flushed turn) |
| `hide` | hide |
| `pin` | toggle reserving screen space vs floating overlay |
| `lock` | show + pin + switch to the default session + reload — used by the CLI hand-off return |
| `widen` | toggle a wider panel |
| `reload` | re-sync history + sessions (after external edits) |

> **Gotcha:** `qs ipc call` matches instances **by `WAYLAND_DISPLAY`**. If it's
> unset, the call reports "No running instances … on display 'unk'" and silently
> no-ops (rc still 0). Anything invoking IPC outside a normal Wayland client (a
> script, a cron job) must `export WAYLAND_DISPLAY=wayland-1` first.
> `openclaw-cli-chat.sh` pins it defensively for exactly this reason.

## 7. The ↗ CLI hand-off

The **↗** button opens the *same* session in a terminal (`openclaw tui --session
ai-flyout`) via `openclaw-cli-chat.sh`, then hides the flyout. However the terminal
exits — `/exit`, Ctrl-D, Ctrl-C, or the window being killed (e.g. a compositor
`close` bind sends SIGTERM → the child bash gets SIGHUP) — the script reopens the
flyout, shown + pinned, on that session. It traps `EXIT` **and** `HUP/INT/TERM`
explicitly, because a killed terminal does **not** run a plain `EXIT` trap.

Note: `openclaw tui` connects to the running gateway over `ws://`; do **not** pass
`--local`, which refuses to start when a gateway is already up.

## 8. Gateway auto-start

If a turn arrives while the OpenClaw gateway is down, the bridge starts it
(`systemctl --user start openclaw-gateway.service`, falling back to `openclaw
gateway start`) and waits for its port before running the turn, emitting a
"⚙ starting OpenClaw…" status line meanwhile. Concurrent turns share one start
(`gatewayStarting` promise). Disable with `OPENCLAW_BRIDGE_AUTOSTART_GATEWAY=0`.

## 9. Panel cosmetics (the scallop / gap notes)

The panel cancels Hyprland's `gaps_out` with negative window margins so the dark
body sits flush to the screen edges (otherwise a wallpaper strip shows above/below/
left of it). The two right-hand corners are drawn as concave "scallop" fillets with
a `Canvas` + `destination-out` arc, so the desktop *beside* the panel appears to
have rounded corners. Header/footer strips and the scallop fillets are **fully
opaque black** on purpose — at the body's ~80% alpha the desktop behind bled through
as grey lines/curves. If you change `gaps_out`, match `edgeGap` in `shell.qml`.

## 10. The keyboard claim — the "typing in the flyout opened the app launcher" fix

The panel takes keyboard focus **on demand** (`WlrKeyboardFocus.OnDemand`): it gets the
keyboard when you click into it, and never steals it just by being open. That is the correct
setting, and it is still what the panel does.

What it collides with is a desktop feature that assumes "no windows on this workspace" means
"nobody is typing anywhere": the omarchy-launcher's *type-to-open* binds, which arm `a`–`z` and
`0`–`9` while the workspace is bare so a plain letter opens the app launcher. A layer-shell
panel is not a window, so the workspace still counted **zero** with this flyout open over it —
and every character typed into the chat box also fired a bind, opening the launcher, which then
took the keyboard and the rest of the sentence.

Neither side could fix this alone. Hyprland's Lua API can report a layer's interactivity
(`none` / `exclusive` / `on_demand`) but offers no way to ask *which* surface currently holds
the keyboard, so the gate cannot tell an on-demand panel that has been clicked into from one
sitting idle — and treating every on-demand panel as "busy" would have disabled type-to-open
permanently, since this flyout is pinned open all day.

So the panel that holds the keyboard says so, in a file:

```
$XDG_RUNTIME_DIR/omarchy-launcher.kb-claim    our layer namespace, or empty
```

`kbClaimProbe` in `shell.qml` watches `Window.active` — true exactly while the compositor has
handed this surface the keyboard, driven by `wl_keyboard.enter`/`leave` — and writes or blanks
the claim through `kbClaimFile`. The gate honours a claim only while a layer with that namespace
is actually mapped, so dying while focused cannot leave type-to-open switched off for the rest
of the session.

The other end lives in `~/.config/hypr/hyprland.lua`, in the `>>> type-to-open >>>` block. The
flyout has no dependency on it: with no launcher installed, the claim file is simply written and
never read.

---

## 11. Structured questions — the "the popup hangs and I have to reboot" fix

ACP is bidirectional. Mid-turn the agent can send the *client* a request and block on the
answer. The bridge already handles one of those (`session/request_permission`, auto-approved —
see §2), but there is a second: an **elicitation**, the structured-input request behind
AskUserQuestion. The agent asks a question with a list of clickable options and waits for an
option id back on the JSON-RPC correlation id.

The flyout cannot answer one. Its wire format to the panel is an OpenAI-style SSE stream of text
chunks — there is no channel for "draw these four buttons, and when one is clicked return its id
against request 42". So the handler used to fall through to its default reply:

```json
{ "id": 42, "error": { "code": -32601, "message": "not supported" } }
```

which looks correct and is the whole bug. A JSON-RPC *error* is not an answer to an elicitation:
the SDK-side call stays pending and keeps waiting. The turn stops dead — no tokens, no error, no
completion — until the SDK's own **15-minute elicitation timeout** fires. From the panel it is
indistinguishable from a hung machine, which is why it got rebooted.

The fix is to treat an elicitation as *answerable in prose*, and never leave it pending:

1. **Detect it.** `isElicitationRequest` matches the method name (`elicit`, `request_input`,
   `ask_user`, `question`, …), and falls back to the payload *shape* — a `questions` or `options`
   array, a `requestedSchema`, a `form`/`url` mode — because builds differ on the method name and
   an unrecognised request is exactly the hang. The shape fallback explicitly refuses
   `session/request_permission`, which also carries an `options` array and has its own
   auto-approve path above this branch; claiming it here would decline every tool permission.
2. **Show it.** `renderElicitation` flattens the payload into ordinary markdown — the question in
   bold, options as a numbered list with their descriptions — prefixed with a line telling the
   reader why it arrived as text and that they can just reply normally. It emits as a `content`
   event, so it lands in the transcript like any other assistant text.
3. **Resolve it immediately.** `elicitationDecline` sends a *successful* result carrying both
   `action: 'decline'` (the ACP elicitation shape) and `outcome: { outcome: 'cancelled' }` (the
   permission-style shape), so whichever field the runtime reads, the call unblocks. The model
   sees a declined question and carries on in plain text — which it is perfectly good at.

The net effect: the question still reaches Jan, the answer still reaches the model, and the turn
cannot hang. The round trip is just one extra chat message instead of a button click.

Rendering runs mid-turn on whatever the model sent, so it is written not to throw; the call site
also wraps it in a `try` so that even a throw cannot stop the decline from being sent. Losing the
question text is survivable, losing the decline is the hang. `test/elicitation.test.js` pins both
halves down, including the `request_permission` misfire.

---

## 12. The chat send is at-most-once — the "it ran my prompt six times" fix

A send is **two** curl runs, and only the first one may be retried.

```
pumpQueue()      curl --retry 5 --retry-connrefused --retry-delay 2 GET /v1/models
                   |  idempotent probe: carries no prompt, starts no turn
                   v
startChatPost()  curl -N -f -X POST /v1/chat/completions   <- no --retry* at all
```

**Why.** The panel streams its turn through `curl` because QML's
`XMLHttpRequest` buffers the whole response and can't render SSE token-by-token
(§1). That puts the retry policy in curl's hands — and `--retry` does **not**
mean "retry only before delivery". Per `man curl`, its *transient* set includes
HTTP **408, 429, 500, 502, 503, 504**, every one of which the bridge can only
answer with *after* it has accepted the POST. So a bridge that 503s — e.g. while
restarting, or hitting the claim-collision path — made curl re-send the same
prompt, and the agent, which has shell and filesystem tools, **ran the turn
again each time**. A "delete the old exports" prompt is not safe to run six
times.

Measured against a stand-in bridge that accepts the POST and replies 503:

| POST flags | deliveries |
|---|---|
| `--retry 5 --retry-connrefused --retry-all-errors` | 6 |
| `--retry 5 --retry-connrefused` (dropping `--retry-all-errors` alone) | **6** |
| no `--retry*` flags, behind the probe | **1** |

Dropping `--retry-all-errors` fixed the dropped-socket case and left the 5xx
case wide open — that flag was never what made a 5xx retry.

**What the probe buys.** The retry budget still exists, it just sits on a
request that is free to re-send. `GET /v1/models` is a constant JSON response
(~0.5 ms against the live bridge), so the extra round-trip is noise next to a
turn. A bridge that is down at send time and comes up a few seconds later is
still waited out silently instead of showing a dead "Can't reach the bridge"
screen, which is what the retry was added for in the first place.

**`-f` on the POST.** Without it curl exits 0 on a 503, and the empty stream
renders as `(no reply)` — which reads like "the agent had nothing to say" and
invites the user to re-send by hand, re-creating the duplicate turn the flags no
longer can. With `-f` an HTTP error is exit 22 and says so, and the decision to
re-send stays with the user. The two failure messages are deliberately
different: the probe failing means **nothing was sent**, the POST failing means
the prompt **was** sent once and was not retried.

Pinned by `test/send-at-most-once.test.js` (argv shape, the 503 delivery count,
and the bridge-restart case).

## 13. The agent registry — switching the chat bot

The name at the top of the panel is a **picker**. It changes which bot answers.
The registry ships 32 built-in agents in four families:

| family | who |
|---|---|
| the local agent | OpenClaw |
| **coding-agent CLIs on this machine** | Claude Code, Codex CLI, opencode, Gemini CLI, Aider |
| **local model runtimes** | LM Studio, LM Studio Bionic, Jan, Ollama, llama.cpp, vLLM, and (as `optional`) GPT4All, KoboldCpp, Text generation WebUI, LocalAI |
| **hosted APIs** | Claude, ChatGPT, Gemini, OpenRouter, Groq, Hugging Face, Grok, DeepSeek, Mistral, Qwen, Z.ai (GLM), Kimi, Cerebras, Together, Fireworks, Perplexity |

Thirty-two entries would be a terrible menu, so **the picker only ever shows what is
actually yours** — see *What shows up* below. On a typical machine it is a handful of
rows.

The panel gained no new knowledge to make that work. It still speaks only
`/v1/chat/completions`, `/sessions` and `/history` — it just passes an `agent` id,
and reads a **display-only** description of each bot from a new `GET /agents`
(label, accent, icon, capabilities, live reachability). Every base URL, API key and
CLI flag stays in the bridge. That boundary is the whole reason this feature is
small: *adding a bot is a registry entry, not a panel change.*

### Chrome that follows the agent

Switching bots re-tints the panel, so "which bot am I in" never needs reading:

| what | follows |
|---|---|
| accent (`colAccent`) — header dot, links, focus ring, selected rows | the agent's `accent` |
| composer placeholder | `"Message <label>…"` |
| header dot filled / hollow | live `ready` from `/agents` |
| **↗** continue-in-terminal | `caps.terminal` — hidden for a bare HTTP endpoint, which has no CLI to continue in |
| claudebar plan strip (and its 90s poll) | `caps.usage` — only agents that actually spend the Claude plan, so a local llama doesn't get a quota bar for a budget it never touches |
| ☰ drawer, live history poll, ✚ New chat | always on — the JSONL store gives every agent real sessions |

The panel reads those from `caps` and never names an agent, so a new registry entry
picks up the right chrome with no QML change.

### Kinds (one adapter each, all in the bridge)

| kind | who | how the turn runs |
|---|---|---|
| `openclaw` | OpenClaw | ACP streaming + one-shot fallback, SQLite transcripts — the original path, untouched |
| `openai` | LM Studio, Bionic, Jan, Ollama, llama.cpp, vLLM, OpenAI, Gemini, OpenRouter, Groq, HF | `POST {baseUrl}/chat/completions`, SSE deltas piped straight through |
| `anthropic` | the Anthropic Messages API | `POST /messages`, `content_block_delta` frames |
| `claude-cli` | **Claude Code on this machine** | `claude -p --output-format stream-json --include-partial-messages`, prompt on **stdin** |
| `cli` | **Codex, opencode, Gemini CLI, Aider** | `args` / `resumeArgs` say how to invoke it, `stream` picks the line-parser |

`cli` is the generalisation of `claude-cli`: these are all the same animal — a
headless one-shot invocation that takes a prompt and streams a reply — so the
spawn/stdin/timeout/exit machinery lives once in `runGenericCli` and each CLI
contributes a short parser in `CLI_PARSERS`:

| agent | invocation | `stream` | resumable |
|---|---|---|---|
| Codex CLI | `codex exec --json … -` | `codex` — `item.*` events around `thread.started` | yes, `exec resume <thread>` |
| opencode | `opencode run --format json` | `opencode` — `part` objects carrying `sessionID` | yes, `-s <session>` |
| Gemini CLI | `gemini -p <prompt>` | `text` — stdout *is* the reply | no |
| Aider | `aider --message <prompt> --no-pretty …` | `text` | no |

Four things that only show up once you run them:

- **Most of these re-send a block with its text grown rather than sending deltas.**
  Codex emits `item.updated` with the *whole* message so far, three times, then
  `item.completed` with the whole thing again. Append naively and the reply renders
  four times. Every parser funnels text through `incrementalEmitter`, which emits
  only what is new for a given block id.
- **They interleave plain log lines into the JSONL.** Anything that isn't a line
  starting with `{` is skipped rather than treated as a protocol error.
- **`text`-mode CLIs decorate a pipe** with colour, OSC hyperlinks and spinner
  frames. `stripAnsi` removes them, carriage-return pass first so a redrawn line is
  dropped together with the escape codes inside it. The child also gets
  `NO_COLOR=1 TERM=dumb CI=1`.
- **Prompts go on stdin unless the agent asks otherwise.** `{prompt}` anywhere in
  `args` means *this CLI wants it in argv* (Aider's `--message`, Gemini's `-p`);
  without it the prompt is written to stdin, which dodges both variadic-flag
  swallowing and `ARG_MAX`. Nothing goes through a shell, so a prompt starting with
  `-` or containing quotes is not a problem.

A stale `cliSession` — the CLI's history pruned, its store moved — doesn't dead-end
the chat: the resume is retried once as a fresh session and the new id recorded.

Two details worth keeping about Claude Code specifically:

- The Claude Code prompt goes on **stdin, never argv**. `--allowed-tools` is
  variadic, so a trailing positional prompt is swallowed as one more tool name and
  the CLI then dies with *"Input must be provided either through stdin or as a
  prompt argument"*. Stdin also sidesteps `ARG_MAX`, which matters because the panel
  folds attachment paths into the message text.
- With `--include-partial-messages` you get both token deltas **and** a final whole
  `assistant` message. The adapter ignores that final text when it already streamed
  deltas, or every reply would render twice.

Reasoning ("thinking") from any of them is shown on the live activity line and
never persisted — accumulated into a sentence first, because the deltas arrive a
word or two at a time and one-at-a-time they read as gibberish.

### Sessions for agents that have no database

Only OpenClaw has a transcript store. For everyone else the bridge keeps the
conversation itself, as append-only JSONL:

```
~/.local/state/openclaw-flyout/chats/<agentId>/<slug>.jsonl       the transcript
~/.local/state/openclaw-flyout/chats/<agentId>/<slug>.meta.json   adapter state
```

and serves it through the **same** `/sessions` and `/history` endpoints. So the
drawer, the live poll, "✚ New chat" and session switching behave identically for
every bot, with no agent-specific branch in the panel. Session keys are
`<agentId>:<slug>`; OpenClaw keeps its historical `agent:main:<name>` shape.

Stateless HTTP agents get the tail of that transcript replayed as context
(`OPENCLAW_FLYOUT_CONTEXT`, default 40 messages) — without it every turn would
arrive with no memory of the last one. Claude Code is the exception: it remembers
the conversation itself, so the bridge stores only its session id in `.meta.json`
and resumes with `--resume`. That is also why ↗ works there — the terminal picks up
the very same conversation (`terminalResumeCmd`, resolved by the bridge and handed
to the panel on `/history`).

The panel remembers **one chat per agent** (`sessionsJson` in its state file), so
switching bots and back returns you to the conversation you were having with each.

### Reachability

`/agents` reports whether each bot can answer *right now*: a loopback connect for
local servers, a key check for hosted ones, a `PATH` lookup for CLIs. The picker
polls it every 15s while open, greys out what isn't there and shows the reason in
the bot's own terms ("nothing is listening on 127.0.0.1:1234. Start the server:
`lms server start`"). Unreachable agents stay **selectable** on purpose: pick one,
start its server, and the dot fills in with your chat already loaded.

*Installed* is not *signed in*. Codex that has never been logged into answers a turn
with a wall of `401` reconnect noise, so a CLI agent can name the file its login
writes (`authFile`) and is greyed out with the actual fix — "run `codex login`" —
until that file exists. No turn is spent finding out.

### What shows up

`hiddenFromPicker` draws one line: **broken is worth a row, not-yours is not.**
Something you use that happens to be down earns a greyed row telling you how to
start it; something you have never had is just noise.

| situation | in the picker? |
|---|---|
| ready | yes |
| local runtime whose port is closed (LM Studio, Jan, Ollama, llama.cpp, vLLM) | yes — greyed, with how to start it |
| CLI installed but signed out | yes — greyed, with the login command |
| CLI not installed at all | no |
| hosted agent with no key | no — it's unconfigured, not broken |
| `optional` local runtime, port closed, never chatted with | no |

`"optional": true` marks the long tail of local runtimes — GPT4All, KoboldCpp, Text
generation WebUI, LocalAI. They appear the moment their port is up, or permanently
once you've had one conversation with them, and are otherwise invisible. The
headline five are deliberately *not* marked, so they keep showing the "start the
server" row they always did. Set `"optional": false` on one to pin it visible, or
`true` on any other to tuck it away.

Note that **LM Studio and Bionic share one runtime and one port** — only one of the
two can serve `127.0.0.1:1234`, so whichever is running is the one that answers.
(**LocalAI and llama.cpp** collide the same way on `8080`.)

Both are listed because they are different bots to talk to; disable the one you
don't use.

### Configuring

The built-in list needs no config file. `~/.config/openclaw-flyout/agents.json`
(see `config/agents.json.example`) is merged over it **by id**, so you name only the
fields you're changing — retune one, `"enabled": false` another, move `"default"`,
or add a new OpenAI-compatible endpoint with no code change. It is re-read when it
changes.

API keys do **not** go in that file: environment variable, or
`~/.config/openclaw-flyout/keys.json` (mode 600), keyed by agent id or env-var name.
They never leave the bridge process — `/agents` publishes no URLs and no keys.

> **Before you widen what the CLI agents may do.** `claude-code` ships read-only
> (`Read,Glob,Grep,WebSearch,WebFetch`) and `codex` ships `--sandbox read-only`
> because *anything local that can POST to the bridge can run a turn* — and the
> bridge still answers any `Origin` (see §2). Give them `Edit`/`Write`/`Bash` or
> `workspace-write`, or add hosted API keys, and that reach grows with them.
> Close the CORS/Host hole first.
>
> The same reasoning is why Aider ships with `--no-auto-commits`: a chat panel
> should not be writing git history behind your back.

Scriptable, like the rest of the panel:

```
qs -c openclaw-sidebar ipc call sidebar agent lmstudio   # switch bot
qs -c openclaw-sidebar ipc call sidebar agents           # toggle the picker
curl -s 127.0.0.1:8787/agents | jq                       # what's available, and why not
```

---

## File map

```
bin/openclaw-ai-bridge.js        the bridge (Node) — also the agent registry
bin/openclaw-cli-chat.sh         ↗ CLI hand-off + reopen-on-exit
bin/openclaw-dashboard.sh        open the Control UI with a token
config/agents.json.example       agent-registry overrides (see §13)
                                 (live copy: <config root>/openclaw-flyout/agents.json)
config/title-flags.json.example  drawer title-flag schema + empty default
                                 (live copy: <config root>/openclaw-flyout/title-flags.json
                                  — ./install.sh --where prints the root)
systemd/openclaw-ai-bridge.service  user service template; install.sh renders it
                                 and pins OPENCLAW_FLYOUT_CONFIG_DIR
quickshell/openclaw-sidebar/
  shell.qml                      the panel
  icons/                         launcher icons
  shortcuts.json.example         starter launcher set (copied to shortcuts.json on install)
install.sh / uninstall.sh        per-user deploy / remove
Makefile                         thin wrapper: make install / uninstall / check
test/                            unit tests (node --test), run by make check
  elicitation.test.js            structured-question handling (§11)
  send-at-most-once.test.js      the chat send's delivery count (§12)
  title-flags.test.js            drawer title flags, and that no token is in the repo
  reconcile.test.js              history window reconciliation (§4)
  poll-protocol.check.js         the history poll's request shape (§4)
```

### Installing over a drifted deployment

`install.sh` overwrites the bridge and `shell.qml` in place, and those are exactly the two
files you end up hand-editing while debugging. That cost real work once — an install on
30 Sep 2026 dropped five weeks of uncommitted live-only bridge fixes (the two described in
§11 and in *Retry budgets* above), recoverable only because a hand-made backup happened to
be next to them.

So the deploy is guarded. If an installed file differs from the checkout, a
`<file>.local-<timestamp>` copy is saved before it is written over; and if it is also
*newer* than the checkout — the signature of a hand-edit the repo does not have yet — the
install **stops** rather than overwriting it. Reconcile into the repo first, diffing against
the saved copy, then re-run. `OPENCLAW_FLYOUT_FORCE=1 ./install.sh` proceeds regardless, and
still takes the backup.

The compositor config is guarded the same way, and for a sharper reason: the installer
appends a `Super+O` bind, but on a machine running a second panel that key may already be
taken (it was — by another flyout — and OpenClaw had been hand-bound to `Super+SHIFT+O`
instead). The old check only looked for the installer's own `>>> openclaw-flyout >>>`
marker, so a hand-wired config looked unconfigured and the block was appended on top,
producing a second conflicting bind on a key the user never chose. Any mention of
`openclaw-sidebar` in `hyprland.lua` now counts as "already wired" and the file is left
untouched.
