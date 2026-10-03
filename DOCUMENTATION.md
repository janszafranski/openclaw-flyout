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
│  Quickshell panel        │  ── GET  /history?session=…  ────▶ │  openclaw-ai-bridge  │
│  (shell.qml)             │  ── GET  /sessions           ────▶ │  (Node)              │
│  view + input + IPC      │  ── POST /v1/chat/completions ───▶ │  data + turn exec    │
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
Body: standard OpenAI chat payload, plus an optional `"session": "<key>"`.
Response: `text/event-stream` of `chat.completion.chunk` deltas.

Two delta shapes are emitted:
- `delta.content` — real assistant text. Standard; every OpenAI client renders it.
- `delta.status` — **non-standard**: transient tool/thinking activity (e.g.
  "⚙ Read", "💭 considering…"). Generic clients ignore the unknown field
  harmlessly; the flyout shows it on a live activity line and never persists it.

Turn execution tries **`openclaw acp`** first (true token-by-token streaming over
JSON-RPC on stdio). If ACP produces nothing or fails *before any text streamed*, it
falls back to the one-shot **`openclaw agent --json`** path (with one retry on
transient errors). If text already streamed and *then* the connection broke, the
turn ends where it is — restarting would duplicate text.

### `GET /sessions`
Returns real, user-facing chats (newest first) for the recent-chats drawer.
Internal/derived sessions (cron jobs + their runs, `flyout-<ts>` throwaways,
probe/test keys) are filtered out by `isChatSession()`. A session whose only
content is bootstrap/harness preamble has a `null` title and is dropped too — the
default flyout session is the one exception (always kept).

### `GET /history?session=<key>`
Returns `{ session, messages: [{role, content}, …] }`, already cleaned (see §1).

### `GET /agents`
The bot picker's menu — see §11. Returns one row per agent with `label`, `accent`,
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
notification. So the flyout **polls** `/history` every few seconds while the panel
is shown (`refreshTimer`, `running: root.shown`). A reply that lands two minutes
after you sent it appears within one poll interval.

`loadHistory()` diffs the fetched list against the current model and **no-ops when
nothing changed**, so polling never causes a flash and costs only one small
`sqlite3 -readonly` read per tick. The read is `-readonly` so it can never block or
corrupt a concurrent gateway write.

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

## 11. The agent registry — switching the chat bot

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
config/agents.json.example       agent-registry overrides (see §11)
systemd/openclaw-ai-bridge.service  user service for the bridge
quickshell/openclaw-sidebar/
  shell.qml                      the panel
  icons/                         launcher icons
  shortcuts.json.example         starter launcher set (copied to shortcuts.json on install)
install.sh / uninstall.sh        per-user deploy / remove
Makefile                         thin wrapper: make install / uninstall / check
```
