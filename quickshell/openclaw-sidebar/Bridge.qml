pragma Singleton
// Bridge — the ONLY thing in this panel that talks to openclaw-ai-bridge.
//
// Everything the UI needs to know about a conversation lives here: which session
// is open, the transcript model, the recent-chats model, whether a turn is in
// flight, and the send queue. The views are dumb: they bind to these properties
// and call these functions. Nothing else in the panel constructs a URL or parses
// a bridge response, which is what keeps the "the panel only knows
// /v1/chat/completions, /sessions and /history" boundary real.
//
// The bridge is also the single source of truth for *cleaning* a transcript
// (banner stripping, machinery filtering) — see openclaw-ai-bridge.js §transcript
// cleaning. There is deliberately no client-side copy of that logic here.
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: bridge

    readonly property string base: "http://127.0.0.1:8787"
    readonly property string defaultSession: "agent:main:ai-flyout"

    // --- conversation state --------------------------------------------------
    property string currentSession: defaultSession   // active chat
    property bool   busy: false                      // a turn is in flight
    property int    elapsed: 0                       // seconds the current turn has been running
    property string activity: ""                     // live tool/thinking status for the in-flight turn

    // Set by shell.qml from the panel's visibility: the live history poll only
    // runs while the panel is actually on screen.
    property bool polling: false

    readonly property var chatModel: chatModelInner
    readonly property var sessionsModel: sessionsModelInner
    ListModel { id: chatModelInner }
    ListModel { id: sessionsModelInner }

    // "Pin the view to the newest message" — emitted only for a DELIBERATE user
    // action (send, session switch). A background poll must never yank the
    // viewport, so it emits historyApplied() instead and the view decides.
    signal followRequested()
    // The transcript model was just rebuilt/extended by a load.
    signal historyApplied()

    Timer {
        interval: 1000; repeat: true; running: bridge.busy
        onTriggered: bridge.elapsed += 1
    }

    // --- persisted session ---------------------------------------------------
    // Persist the last-selected session to DISK so a full relaunch (process death, login,
    // caelestia restart) restores the chat you were on instead of resetting to the
    // hardcoded default above. An in-memory property can't survive process restart, which
    // is why the flyout kept reopening on the previous chat. (JsonAdapter <-> small file.)
    FileView {
        id: stateFile
        path: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/quickshell/openclaw-sidebar.json"
        watchChanges: false
        JsonAdapter {
            id: stateAdapter
            property string lastSession: bridge.defaultSession
        }
        onLoaded: {
            // Only restore a REAL chat session. A cron/run/hook/subagent key (which can
            // leak into lastSession) has no visible history → the flyout would open
            // blank on a session you can't even see in the drawer. Fall back to the
            // default flyout session in that case.
            var s = stateAdapter.lastSession;
            if (!bridge.isRestorableSession(s)) s = bridge.defaultSession;
            bridge.currentSession = s;
            bridge.loadHistory(bridge.currentSession);
        }
        Component.onCompleted: reload()
    }

    function saveLastSession(key) {
        stateAdapter.lastSession = key;
        stateFile.writeAdapter();
    }

    // ---- session keys -------------------------------------------------------
    // Is this key worth REOPENING the panel on, and worth writing to disk?
    //
    // This is deliberately NOT a copy of the bridge's isChatSession(): that answers
    // a different question ("does this belong in the recent-chats drawer?"), it is
    // the only implementation of it, and /sessions has already applied it by the
    // time the drawer sees a key. Keeping a second copy of that heuristic here is
    // exactly what drifted before — the QML copy missed `:subagent:` and rejected
    // any name merely CONTAINING "test", so a real chat called `latest-notes` was
    // silently unrestorable.
    //
    // What remains is the structural question only: a cron job, one of its runs, a
    // hook/node callback or a sub-agent turn is machine-generated and was never a
    // conversation a human opened. That rule is five tokens, has no heuristics to
    // get wrong, and is pinned on the bridge side by test/bridge.test.js
    // ("isInternalSessionKey").
    //
    // The `agent:main:flyout-<ts>` keys ARE restorable: since the bridge stopped
    // pinning them back to the default session they are ordinary sessions, with
    // their own history and their own row in the drawer, so reopening one is not
    // reopening a blank panel.
    function isRestorableSession(key) {
        if (!key || !key.length) return false;
        return !/:cron:|:run:|:hook:|:node:|:subagent:/.test(key);
    }

    // ---- data layer (bridge /sessions, /history) ---------------------------

    function loadSessions() {
        var xhr = new XMLHttpRequest();
        xhr.open("GET", bridge.base + "/sessions");
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE || xhr.status !== 200) return;
            try {
                var d = JSON.parse(xhr.responseText);
                sessionsModelInner.clear();
                for (var i = 0; i < d.sessions.length; i++) {
                    var s = d.sessions[i];
                    sessionsModelInner.append({ "key": s.key, "title": s.title || s.key });
                }
            } catch (e) { /* ignore */ }
        };
        xhr.send();
    }

    // How many of the NEWEST messages a body fetch asks for. Unbounded /history was
    // 3.45 MB / 2.3 s per tick on a real store (2601 messages), re-parsed in the
    // render thread; 200 is more than the panel can show without scrolling for a
    // long while, and the scroll-up case refetches nothing because the window is
    // reconciled against the model rather than replacing it.
    readonly property int histLimit: 200

    // ---- poll bookkeeping ---------------------------------------------------
    // A tick is CONDITIONAL: ask /history/version (49 bytes, one indexed query)
    // and fetch a body only when that number moved. At rest that is the entire
    // cost of a tick. Both requests carry an in-flight guard — at 2.3 s/req
    // against a 3 s timer the old code already nearly overlapped itself, and a
    // slower box or a bigger transcript piled requests up.
    property bool histInFlight: false
    property double histInFlightAt: 0
    property bool verInFlight: false
    property double verInFlightAt: 0
    // Last version we actually APPLIED, and the session it belongs to. Cleared on
    // a session switch so the next tick always fetches a body.
    property int  histVersion: -1
    property string histVersionKey: ""
    // A request that never reaches DONE (bridge killed mid-response) must not
    // wedge the guard forever.
    readonly property int histStaleMs: 20000

    function histBusy(flag, since) { return flag && (Date.now() - since) < bridge.histStaleMs; }

    // Forget the cached version so the next poll re-fetches a body. Call whenever
    // the session changes underneath us.
    function resetHistVersion() { bridge.histVersion = -1; bridge.histVersionKey = ""; }

    // Conditional poll tick: cheap version probe, body only when it changed.
    function pollHistory(key) {
        if (bridge.histVersionKey !== key) { bridge.loadHistory(key); return; }
        if (bridge.histBusy(bridge.verInFlight, bridge.verInFlightAt)) return;
        if (bridge.histBusy(bridge.histInFlight, bridge.histInFlightAt)) return;
        bridge.verInFlight = true;
        bridge.verInFlightAt = Date.now();
        var xhr = new XMLHttpRequest();
        xhr.open("GET", bridge.base + "/history/version?session=" + encodeURIComponent(key));
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            bridge.verInFlight = false;
            if (xhr.status !== 200) return;
            try {
                var d = JSON.parse(xhr.responseText);
                // Only the session we asked about, and only if it moved.
                if (d.session === key && d.version !== bridge.histVersion) bridge.loadHistory(key);
            } catch (e) { /* ignore */ }
        };
        xhr.send();
    }

    // Reconcile a WINDOW of the newest messages against chatModel. `next` and the
    // model both end at "newest", but the model may hold optimistic rows the store
    // hasn't got yet, and (once the chat is longer than histLimit) the window no
    // longer starts where the model does. So find the offset at which the window
    // lines up with the model's tail, then append only what's past it:
    //   - window sits inside the model, nothing past it -> no change (store lags,
    //     or we're already up to date). This is what protects the just-typed
    //     prompt and the streamed reply from being clear()ed away.
    //   - window lines up and extends past the model     -> append the tail only,
    //     which leaves scroll position untouched. A clear()+refill of a 200-row
    //     model resets the viewport on every poll — the "scroll up, snap back,
    //     repeated chunks" bug.
    //   - no alignment at all                            -> history genuinely
    //     diverged (session switch, an edit rewrote it): clear() and refill.
    // Returns true if the model changed. Pinned by test/reconcile.test.js.
    function reconcileHistory(next) {
        var c = chatModelInner.count;
        var n = next.length;
        if (c === 0) {
            for (var f = 0; f < n; f++) chatModelInner.append(next[f]);
            return n > 0;
        }
        // Snapshot the model once: ListModel.get() mints a JS wrapper per call, and
        // the alignment search below is O(c*n) in the worst case. c reads, then
        // plain string compares.
        var cur = [];
        for (var s = 0; s < c; s++) { var r = chatModelInner.get(s); cur.push(r.role); cur.push(r.content); }
        // Smallest offset wins, which is the longest overlap, which is the most
        // conservative read of "these are the same conversation".
        for (var o = 0; o < c; o++) {
            var overlap = Math.min(n, c - o);
            var ok = true;
            for (var i = 0; i < overlap; i++) {
                if (cur[2 * (o + i)] !== next[i].role || cur[2 * (o + i) + 1] !== next[i].content) { ok = false; break; }
            }
            if (!ok) continue;
            if (n <= overlap) return false;              // fully contained -> nothing new
            for (var a = overlap; a < n; a++) chatModelInner.append(next[a]);
            return true;
        }
        chatModelInner.clear();
        for (var k = 0; k < n; k++) chatModelInner.append(next[k]);
        return true;
    }

    // The bridge already returns display-ready messages: the "[Working directory: …]"
    // banner is stripped and pure-machinery rows (NO_REPLY, harness preamble) are
    // dropped server-side in parseTranscript(). So this is a thin loader — no
    // client-side cleaning to keep in sync with the bridge.

    function loadHistory(key) {
        if (bridge.histBusy(bridge.histInFlight, bridge.histInFlightAt)) return;
        bridge.histInFlight = true;
        bridge.histInFlightAt = Date.now();
        var xhr = new XMLHttpRequest();
        xhr.open("GET", bridge.base + "/history?session=" + encodeURIComponent(key)
                        + "&limit=" + bridge.histLimit);
        xhr.onreadystatechange = function() {
            if (xhr.readyState !== XMLHttpRequest.DONE) return;
            bridge.histInFlight = false;
            if (xhr.status !== 200) return;
            try {
                var d = JSON.parse(xhr.responseText);
                // A reply for a session we've since switched away from must not be
                // applied to the one now on screen.
                if (d.session !== key || key !== bridge.currentSession) return;
                var next = [];
                for (var i = 0; i < d.messages.length; i++) {
                    var m = d.messages[i];
                    next.push({ "role": m.role, "content": m.content });
                }
                // RESTORE-AFTER-RELOAD must win over the busy guard. If Quickshell
                // hot-reloads mid-turn, a fresh empty model gets only the in-flight
                // turn appended (~1-2 rows) while the store holds the whole window.
                // That's not the clobber case — it's the opposite — so we MUST adopt
                // the store here even while busy. (Threshold 4 leaves headroom for a
                // normal streaming turn's own rows.)
                var restoring = (next.length >= chatModelInner.count + 4);
                // Otherwise bail while a turn is in flight: the gateway writes a turn
                // to SQLite only on completion, so between "user hits send" and "reply
                // flushed" the store is BEHIND what we show. reconcileHistory() treats
                // that as "contained, no change", but there is no point paying for the
                // diff — and the version must NOT be recorded, or we'd stop polling
                // for the very turn we're waiting on.
                // ...and not when the model is EMPTY: there is no optimistic state to
                // protect there, and bailing left a switch made mid-turn (which clears
                // first — see switchSession) staring at a blank panel until the turn
                // finished.
                if (bridge.busy && !restoring && chatModelInner.count > 0) return;
                if (typeof d.version === "number") {
                    bridge.histVersion = d.version;
                    bridge.histVersionKey = key;
                }
                if (!bridge.reconcileHistory(next)) return;   // identical → no repaint, no flash
                // Pin to newest ONLY if the user is already parked at the bottom.
                // MessageList decides that — it owns the viewport — so we just say
                // "the transcript changed". If they scrolled up to read history, a
                // background poll must not drag them to the end. A session switch /
                // send emits followRequested() instead, which does force it.
                bridge.historyApplied();
            } catch (e) { /* ignore */ }
        };
        xhr.send();
    }

    function reloadSoon() { bridge.loadHistory(bridge.currentSession); }

    function switchSession(key) {
        bridge.currentSession = key;
        bridge.resetHistVersion();   // the cached version belongs to the old chat
        // Drop the outgoing transcript BEFORE loading the new one. reconcileHistory()
        // would rebuild on divergence anyway, but only once /history answers — until
        // then the old chat's text sits on screen under the new chat's header, and
        // the busy guard below would keep it there for the whole of an in-flight
        // turn. Clearing makes the switch immediate and unconditional.
        chatModelInner.clear();
        // A turn still streaming belongs to the session we just left, and its row
        // index means nothing against this model. Detach it so its deltas (and the
        // onExited fallback text) can't land on a row of the transcript we are about
        // to show. The turn still completes and flushes to the store, so switching
        // back shows it in full.
        bridge.curIdx = -1;
        // A deliberate switch should land on the newest message.
        bridge.followRequested();
        bridge.loadHistory(key);
        // Only persist a restorable key — never a cron/subagent key that would reopen blank.
        if (bridge.isRestorableSession(key)) bridge.saveLastSession(key);
    }

    // A REAL new session: `agent:main:flyout-<ts>` is created on demand by the
    // gateway on the first turn (`openclaw acp` runs without --require-existing),
    // the bridge no longer coerces it back to the default, and it shows up in the
    // drawer once it has a message — so that is the way back to it, alongside the
    // on-disk lastSession which reopens it after a relaunch.
    function newChat() {
        bridge.currentSession = "agent:main:flyout-" + Date.now();
        chatModelInner.clear();
        // Detach any still-streaming turn — it belongs to the session we just left.
        bridge.curIdx = -1;
        bridge.resetHistVersion();
        bridge.saveLastSession(bridge.currentSession);
    }

    // Emptying the model without forgetting the version would leave the poll
    // (which only fetches a body when the version MOVES) with nothing to do, so the
    // panel would stay blank until the next turn.
    function clearChat() { chatModelInner.clear(); bridge.resetHistVersion(); }

    // --- streaming chat turn -------------------------------------------------
    // QML's XMLHttpRequest buffers the whole response and won't expose partial
    // text during LOADING, so SSE deltas can't render token-by-token through it.
    // Instead we run `curl -N` via a Process and parse stdout line-by-line as it
    // arrives (SplitParser), updating the message live.
    property string streamBuf: ""
    property int    curIdx: -1

    // Is the streaming row this turn claimed still a row of the model on screen?
    // Two ways it stops being one: switchSession/newChat set curIdx to -1 because
    // the view moved to another chat, or the model shrank under it (a clear, or
    // reconcileHistory rebuilding on a diverged window). Writing through either
    // would put this turn's text into someone else's transcript, or past its end.
    function rowLive(i) { return i >= 0 && i < chatModelInner.count; }

    Process {
        id: chatProc
        stdout: SplitParser {
            splitMarker: "\n"
            // A segment may hold several lines or a stray leading blank line, so scan
            // every line for a `data:` payload rather than assuming one clean line.
            onRead: function(seg) {
                var lines = seg.split("\n");
                var changed = false;
                for (var i = 0; i < lines.length; i++) {
                    var ln = lines[i];
                    if (ln.indexOf("data:") !== 0) continue;
                    var data = ln.replace(/^data:\s*/, "");
                    if (data === "" || data === "[DONE]") continue;
                    try {
                        var j = JSON.parse(data);
                        var d = j.choices && j.choices[0] ? j.choices[0].delta : null;
                        if (!d) continue;
                        // Real assistant text: append to the bubble and clear the activity line.
                        if (typeof d.content === "string" && d.content.length) {
                            bridge.streamBuf += d.content;
                            bridge.activity = "";
                            changed = true;
                        // Tool/thinking activity (bridge-only field): show live, don't persist.
                        } else if (typeof d.status === "string") {
                            bridge.activity = d.status;
                        }
                    } catch (e) { /* partial line — completes on next read */ }
                }
                // curIdx is -1 once the view has moved off this turn's session
                // (switchSession / newChat), and the model may also be shorter than
                // it was. Only write while the target row still exists.
                if (changed && bridge.rowLive(bridge.curIdx))
                    chatModelInner.set(bridge.curIdx, { "role": "assistant", "content": bridge.streamBuf });
            }
        }
        onExited: function(exitCode, exitStatus) {
            bridge.busy = false;
            bridge.activity = "";
            if (bridge.rowLive(bridge.curIdx) && bridge.streamBuf.length === 0)
                chatModelInner.set(bridge.curIdx, { "role": "assistant",
                    "content": bridge.sendFailureText(exitCode) });
            bridge.loadSessions();   // refresh recent-chats
            settleTimer.restart();   // hold the history poll off until the turn flushes
            bridge.pumpQueue();      // send next queued message, if any
        }
    }

    // What to show when the POST that carried the prompt produced no assistant
    // text. Only ever called for the delivered request, so it can say "sent".
    function sendFailureText(exitCode) {
        if (exitCode === 0) return "(no reply)";
        // 22 = -f/--fail: the bridge answered, with an HTTP error status. It is
        // up, it just refused this turn (e.g. a 503 while restarting). Curl is
        // deliberately not retrying that for us — see pumpQueue() — so say so
        // plainly and leave the decision to re-send with the user.
        if (exitCode === 22)
            return "**The bridge refused this turn** (HTTP error). The prompt was sent once and not retried — send it again if you want to retry.";
        return "**Can't reach the bridge.** Is `openclaw-ai-bridge.service` running? (curl exit " + exitCode + ")";
    }

    // Preflight failure wording. Distinct from sendFailureText() on purpose: the
    // prompt never left the machine here, and an exit 22 on the probe means the
    // bridge is answering but rejecting us (e.g. the loopback guard), not that a
    // turn was refused.
    function preflightFailureText(exitCode) {
        if (exitCode === 22)
            return "**The bridge rejected the connection** (HTTP error on `/v1/models`). Nothing was sent.";
        return "**Can't reach the bridge.** Is `openclaw-ai-bridge.service` running? (curl exit " + exitCode + ")";
    }

    // ---- send queue (input never blocks; sends run sequentially) -----------
    property var pending: []

    function sendMessage(text) {
        var t = (text || "").trim();
        if (t.length === 0) return;
        // The user just sent — always follow to the bottom, even if they'd
        // scrolled up to read history (which would have cleared stickToBottom).
        bridge.followRequested();
        chatModelInner.append({ "role": "user", "content": t });
        bridge.pending.push(t);
        bridge.pumpQueue();
    }

    // The prompt for the turn being set up, held between the preflight probe and
    // the POST that carries it.
    property string outgoing: ""

    // A send is two curl runs, and the retry budget sits on the FIRST one only.
    //
    // `--retry` does not mean "retry before delivery". It retries curl's
    // "transient" errors, and per `man curl` those include HTTP 408, 429, 500,
    // 502, 503 and 504 — all of which the bridge can only answer with AFTER it
    // has accepted the POST. So a bridge that 503s mid-turn made curl re-send
    // the same prompt up to 5 more times, and the agent — which has shell and
    // filesystem tools — ran the turn again each time. Measured against a server
    // that accepts the POST and replies 503: 6 deliveries. Dropping
    // --retry-all-errors (6a606f1 -> 81c8f26) did not change that number.
    //
    // So: spend the retry budget on a cheap idempotent `GET /v1/models`, which
    // can be re-sent as often as curl likes because it carries no prompt and
    // starts no turn. Once that answers, the bridge is up, and the POST goes out
    // with no retry flags at all — delivered at most once, by construction.
    // Keeps the "ride out a bridge restart instead of showing a dead screen"
    // behaviour 6a606f1 was added for, at the cost of one extra round-trip.
    // See test/send-at-most-once.test.js, which pins both halves down.
    function pumpQueue() {
        if (bridge.busy || bridge.pending.length === 0) return;
        var t = bridge.pending.shift();
        bridge.busy = true;
        bridge.elapsed = 0;
        chatModelInner.append({ "role": "assistant", "content": "…" });
        bridge.curIdx = chatModelInner.count - 1;
        bridge.streamBuf = "";
        bridge.activity = "";
        bridge.outgoing = t;

        // ~5 tries over ~10 s covers a bridge restart. --max-time caps the whole
        // probe so a hung bridge can't wedge the queue instead of erroring.
        preflightProc.command = ["curl", "-s", "-o", "/dev/null", "-f",
            "--retry", "5", "--retry-connrefused", "--retry-delay", "2",
            "--max-time", "30",
            bridge.base + "/v1/models"];
        preflightProc.running = true;
    }

    // Phase 1: idempotent probe. Nothing here carries the prompt, so every retry
    // it makes is free of side effects.
    Process {
        id: preflightProc
        onExited: function(exitCode, exitStatus) {
            if (exitCode === 0) {
                bridge.startChatPost();
                return;
            }
            // Never delivered, so the turn definitively did not run. Fail the
            // bubble and move the queue along rather than POSTing into the dark.
            bridge.outgoing = "";
            bridge.busy = false;
            bridge.activity = "";
            if (bridge.rowLive(bridge.curIdx))
                chatModelInner.set(bridge.curIdx, { "role": "assistant",
                    "content": bridge.preflightFailureText(exitCode) });
            bridge.pumpQueue();
        }
    }

    // Phase 2: the real turn. curl -N = unbuffered so SSE deltas render live;
    // payload passed as a single argv (no shell, no quoting issues).
    function startChatPost() {
        var payload = JSON.stringify({
            "model": "openclaw",
            "session": bridge.currentSession,
            "messages": [{ "role": "user", "content": bridge.outgoing }],
            "stream": true
        });
        bridge.outgoing = "";
        // Deliberately NO --retry* flags on this request: it carries the prompt,
        // and any retry of it runs the turn a second time. -f/--fail so an HTTP
        // error status surfaces as a failure (exit 22) instead of being rendered
        // as a bare "(no reply)", which just invites the user to re-send by hand.
        chatProc.command = ["curl", "-N", "-s", "-f", "-X", "POST",
            bridge.base + "/v1/chat/completions",
            "-H", "Content-Type: application/json",
            "-d", payload];
        chatProc.running = true;
    }

    // ---- polling ------------------------------------------------------------

    // On startup fetch history + recent chats. The bridge (systemd) may not be up
    // yet at login, so retry a few times until data arrives, then stop.
    property int bootTries: 0
    Timer {
        id: bootTimer
        interval: 1200; repeat: true; running: true
        onTriggered: {
            bridge.bootTries += 1;
            bridge.loadHistory(bridge.currentSession);
            bridge.loadSessions();
            if (sessionsModelInner.count > 0 || chatModelInner.count > 0 || bridge.bootTries >= 6)
                bootTimer.running = false;
        }
    }

    // LIVE POLL while the panel is open. The gateway writes a turn to SQLite only
    // when the turn COMPLETES — and replies routinely take ~2 MINUTES. A short
    // burst after open therefore gave up long before the reply landed, so the
    // flyout showed the user's message but never the response. Instead, keep
    // polling every few seconds for as long as the panel is shown: a reply that
    // finishes 2 min later appears within one poll interval. The poll only runs
    // while `polling`.
    //
    // A tick is CONDITIONAL — `pollHistory` asks /history/version (49 bytes, one
    // indexed query) and only fetches a transcript body when that number moved.
    // At rest that is the whole cost of a tick. It used to be an unbounded
    // /history: 3.45 MB and ~2.3 s per tick, re-parsed in the render thread,
    // which is what the flash/scroll-snap work-arounds above were really fighting.
    Timer {
        id: refreshTimer
        interval: 3000; repeat: true
        running: bridge.polling && !bridge.busy && !settleTimer.running
                                            // pause while a turn streams: the poll
                                            // reads SQLite, which lacks the in-progress
                                            // reply (written only on completion), so a
                                            // mid-turn poll would clear()+refill and
                                            // wipe the streamed text — the flicker.
                                            // settleTimer holds the poll off briefly
                                            // after a turn so the just-finished reply
                                            // has flushed to SQLite before we diff.
        triggeredOnStart: true         // poll immediately on show, then every 3s
        onTriggered: bridge.pollHistory(bridge.currentSession)
    }
    // After a streamed turn ends, wait for the gateway to flush it to SQLite before
    // re-enabling the poll — otherwise the first post-turn diff wipes the reply that
    // the stream just rendered. Started from chatProc.onExited.
    Timer {
        id: settleTimer
        interval: 4000; repeat: false; running: false
    }
}
