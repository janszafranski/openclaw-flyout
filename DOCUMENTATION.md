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
> script, a cron job) must export it first. **Discover it, never hardcode it:** the
> socket is `wayland-0` on most systems, `wayland-1` on some, and anything at all in
> a second session — a literal turns the defensive fallback into a guaranteed miss.
> `openclaw-cli-chat.sh` and the tray both scan `$XDG_RUNTIME_DIR/wayland-[0-9]*`
> and take the first socket they find.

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
as grey lines/curves.

Both numbers are compositor-specific and neither is written in `shell.qml` any more:
they come from `Platform.edgeGap` and `Platform.scallop` (§11). If you change
`gaps_out` or `decoration:rounding`, set the matching key in `platform.json` rather
than editing QML.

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

## 11. Running on KDE Plasma — the platform layer

The panel itself never needed porting. It is a `zwlr_layer_shell_v1` surface, and **KWin
implements that protocol too** — so `PanelWindow`, `exclusiveZone` and
`WlrKeyboardFocus.OnDemand` all have a real implementation on either desktop. What was not
portable was a handful of hardcoded Hyprland numbers and tool names scattered through
`shell.qml`. They now live in **`Platform.qml`** (a `pragma Singleton`), derived from the
running session and overridable from `platform.json`.

X11 stays out of scope on purpose: layer-shell is a Wayland protocol, so there is nothing to
port to. The panel needs a Wayland session on either desktop.

### What Platform decides

| Property | Hyprland | Plasma | Why it has to differ |
|----------|----------|--------|----------------------|
| `edgeGap` | `10` | `0` | Hyprland insets anchored layer surfaces by `general:gaps_out`; the panel cancels that with negative margins. **KWin does not inset at all**, and negative layer-shell margins are not well defined in the protocol — applying them on Plasma pushed the header strip off-screen to fix a gap that was never there. |
| `scallop` | `18` | `0` | The concave corner fillets must match the compositor's window rounding (`decoration:rounding`, 18 on omarchy) or they carve black notches out of nothing. Plasma's default rounding is 0, so `0` disables the fillets entirely (the `Canvas` items go `visible: false`). |
| `kbClaim` | `true` | `false` | The type-to-open interlock of §10. Only omarchy's launcher reads the claim file; elsewhere we skip the write rather than silently no-op. |
| `terminal` | `alacritty`… | `konsole`… | Resolved **by capability**, see below. |
| `picker` | `zenity`… | `kdialog`… | Likewise. |

Hyprland is detected by **`HYPRLAND_INSTANCE_SIGNATURE`**, which Hyprland sets for every
client it launches — a stronger signal than `XDG_CURRENT_DESKTOP`, which is user-settable and
which omarchy leaves as `Hyprland` even inside a nested session.

Every key can be overridden in
`~/.config/quickshell/openclaw-sidebar/platform.json` (see `platform.json.example`), so a user
on a third compositor retunes without editing QML. The file is watched, so edits apply live. A
half-written file keeps the *previous* values rather than dropping to defaults: `watchChanges`
fires on truncate as well as on close, so a plain `editor > platform.json` momentarily reads as
empty and would otherwise relayout the panel twice on every save.

### Terminal and picker are resolved by capability, never by name

A name is not a capability — hardcoding `alacritty` is exactly what made the **↗** hand-off dead
on a stock Plasma box. One `sh` process at startup asks which of the candidates is actually on
`PATH`, preferring the desktop's own (`konsole` under Plasma, `alacritty` elsewhere), and
`$TERMINAL` beats both.

Each terminal's "now run this program" flag differs, and getting it wrong silently opens an
empty shell instead of the chat — so the flag is part of the spec table in `Platform.qml`
(`konsole -e`, `kitty` bare, `wezterm start --`, …). An unknown `$TERMINAL` gets `-e`, the most
widely understood convention.

For the file picker we call the **portal backends** (`kdialog`, `zenity`) directly rather than
`org.freedesktop.portal.FileChooser` itself: those are what xdg-desktop-portal-kde/-gtk would
raise anyway, so the user sees the same native dialog, and Quickshell has no portal binding (the
raw D-Bus call needs a `Response` subscription opened before the method call or the reply is
lost). When neither exists the 📎 button reports itself disabled instead of failing silently —
drag-and-drop still works.

Callers that *bake* the result into a file on disk (the seeded `shortcuts.json`) must wait for
`Platform.ready`, or they persist the wrong terminal.

### Installing the shortcut on Plasma

`install.sh` no longer prints a "now bind this yourself" notice. On Plasma it writes a
`openclaw-flyout.desktop` that execs the IPC toggle and registers **Meta+O** against it with
`kwriteconfig6` (falling back to `kwriteconfig5`) in `kglobalshortcutsrc` —
kglobalaccel keys shortcuts *by desktop file*, so the toggle needs its own entry. kglobalaccel
caches that file, so the new bind stays inert until it is told to reread it
(`org.kde.KGlobalAccel.reloadConfiguration`); if that call fails the installer says so and names
the fallback rather than leaving a silently dead keybind.

### Verified on target

Smoke-tested against **KWin 6.8** (`kwin_wayland --virtual`, `XDG_CURRENT_DESKTOP=KDE`), which
settles the two questions the design could not answer on paper:

- **The surface maps**, full-height on the left, header flush at `y=0` — which is also the direct
  proof that `edgeGap` must be 0 here: the same panel with Hyprland's `-10` margins loses its
  header off the top of the screen.
- **KWin honours `exclusiveZone` for a left-anchored third-party layer surface.** A *maximized*
  window fills exactly the screen minus the panel — the maximize work area, not just placement
  policy, is reduced.
- **`OnDemand` keyboard focus works**: clicking the chat box gives it the focus ring, and
  keystrokes land in it. (Tested by injecting a real click + keys over
  `org_kde_kwin_fake_input`, which KWin offers at v6.)

The fallback if `exclusiveZone` ever misbehaves on another compositor is `pinned: false`
(overlay mode), which needs no protocol support at all.

## 12. The panel-state file — how the tray knows

```
$XDG_RUNTIME_DIR/openclaw-flyout.state   {"state":"open"|"closed","pid":N,"ns":"…"}
```

The tray used to answer *"is the flyout open?"* by grepping `hyprctl layers` for our layer
namespace. That is Hyprland-only, so off Hyprland the whole tray was dead weight: `flyout_open()`
was permanently `False`, the icon never lit, the checkbox never synced and "hide" never fired.

It also could not tell **"closed"** from **"not running at all"** — which matters, because the
header's ✕ calls `Qt.quit()`. After that the tray went on sending IPC into the void with no way
to notice. With the state file it offers to *start* the panel instead.

So the panel states its own condition and any compositor's tray can read it. The **pid** is what
makes the file trustworthy: a reader checks the process is alive, so a file left behind by a
crash (or by a kill that skipped `Component.onDestruction`) reads as "not running" rather than as
a stale "open". Writes are atomic because the tray polls it — never let it read a half-written
file. A clean exit deletes the file, so the tray sees "not running" immediately instead of
waiting to notice the pid is gone.

---

## File map

```
bin/openclaw-ai-bridge.js        the bridge (Node)
bin/openclaw-cli-chat.sh         ↗ CLI hand-off + reopen-on-exit
bin/openclaw-dashboard.sh        open the Control UI with a token
systemd/openclaw-ai-bridge.service  user service for the bridge
tray/openclaw-flyout-tray        SNI tray icon (reads the panel-state file, §12)
quickshell/openclaw-sidebar/
  shell.qml                      the panel
  Platform.qml                   every compositor/desktop assumption, in one singleton (§11)
  platform.json.example          optional per-compositor overrides (documented inline)
  icons/                         launcher icons
  shortcuts.json.example         starter launcher set (copied to shortcuts.json on install)
install.sh / uninstall.sh        per-user deploy / remove
Makefile                         thin wrapper: make install / uninstall / check
```
