//@ pragma UseQApplication
// OpenClaw flyout — a standalone, pinnable left-docked chat panel that talks to
// the OpenClaw agent via the local bridge (127.0.0.1:8787).
// Shell-agnostic: runs as its own Quickshell instance (`qs -c openclaw-sidebar`),
// so it survives your compositor's package updates. Toggle over IPC:
//   qs -c openclaw-sidebar ipc call sidebar toggle
//
// Features: live-polling history, recent-chats drawer (☰), per-session history,
// new chat, session-scoped sends, streaming replies, CLI hand-off (↗), and a
// customisable launcher bar — backed by bridge endpoints /sessions and /history.
//
// This file is the SURFACE and the IPC, and nothing else: the layer-shell window
// with its compositor work-arounds, and the `qs ipc` entry points. Everything
// else lives beside it, one job per file:
//
//   Theme.qml       (singleton) the palette
//   Config.qml      (singleton) panel geometry + launcher shortcuts on disk
//   Bridge.qml      (singleton) all talk to openclaw-ai-bridge; conversation state
//   PanelBody.qml              everything inside the surface, and how it's wired
//   Header.qml                 the 48px title strip
//   SessionsDrawer.qml         the ☰ recent-chats list
//   MessageList.qml            the transcript + live activity line
//   UsageStrip.qml             claudebar usage strip + its detail panel
//   InputBar.qml               attachments, prompt box, Send, mic
//   LauncherBar.qml            the shortcut buttons along the bottom
//   PrefsOverlay.qml           the shortcut editor
//   _LoadCheck.qml             dev-only: `make check` loads all of the above
import QtQuick
import Quickshell
import Quickshell.Wayland
import Quickshell.Io        // IpcHandler

ShellRoot {
    id: root

    // --- window state ---
    property bool shown: true
    property bool pinned: true            // pinned = reserve screen space (windows tile beside it)
    property bool remapping: false        // startup restack: unmap→remap to jump above the bar
    property int  restackCount: 0

    // The live history poll only runs while the panel is actually on screen.
    Binding { target: Bridge; property: "polling"; value: root.shown }

    IpcHandler {
        target: "sidebar"
        function toggle(): void { root.shown = !root.shown }
        function show(): void   { root.shown = true; if (!Bridge.busy) Bridge.reloadSoon() }  // always reopen on the current chat, catching a just-flushed turn
        function hide(): void   { root.shown = false }
        function pin(): void    { root.pinned = !root.pinned }
        // show + pin (CLI hand-off return). The ↗ terminal ALWAYS runs on
        // `agent:main:ai-flyout` (`openclaw tui --session ai-flyout`), so on return
        // we must (a) switch the flyout to that canonical session — the flyout may
        // have been on an ephemeral `flyout-<ts>` "new chat" key — and (b) reload
        // history from the store, since the terminal's turns are not in the flyout's
        // in-memory chatModel. Without this the flyout reopens stale, missing
        // everything typed in the terminal.
        function lock(): void {
            root.shown = true;
            root.pinned = true;
            // Go through switchSession, not a bare assignment to currentSession: the
            // switch is what clears the outgoing transcript and detaches a turn still
            // streaming on the chat we are leaving (it also resets the cached history
            // version). Assigning the key alone left the previous chat's text on
            // screen whenever it was longer, and its stream writing into this one.
            Bridge.switchSession(Bridge.defaultSession);
            Bridge.reloadSoon();   // burst-reload: the terminal's last turn may still be flushing to SQLite
        }
        function widen(): void  { Config.toggleWidth() }
        function clear(): void  { Bridge.clearChat() }
        function reload(): void { Bridge.reloadSoon(); Bridge.loadSessions() }  // re-sync after CLI edits
    }

    PanelWindow {
        id: win
        visible: root.shown && !root.remapping
        color: "transparent"
        // extra `scallop` px on the right so the concave corner fillets can overhang the
        // desktop and give IT rounded corners. exclusiveZone still reserves only panelWidth.
        implicitWidth: Config.caeBar + Config.panelWidth + Config.scallop

        anchors { left: true; top: true; bottom: true }
        // Cancel Hyprland's gaps_out (Config.edgeGap). Hyprland insets anchored
        // layer-shell surfaces by general:gaps_out, so the panel was placed at
        // x=60 y=10 h=1420 — leaving a 10px wallpaper strip ABOVE, BELOW, and to the
        // LEFT of the dark boxes (the "transparent layer showing past the boxes").
        // Negative margins on the three anchored edges pull the surface back flush to
        // the screen edges. If gaps_out changes, change Config.edgeGap.
        margins { top: -Config.edgeGap; bottom: -Config.edgeGap; left: -Config.edgeGap }
        exclusiveZone: root.pinned ? Config.caeBar + Config.panelWidth : 0

        // input only over the real panel; the caeBar strip on the left stays click-through so
        // Caelestia's bar underneath keeps receiving clicks, and the overhang strip on the right
        // stays click-through to the desktop.
        mask: Region { x: Config.caeBar; y: 0; width: Config.panelWidth; height: win.height }

        WlrLayershell.namespace: "openclaw-sidebar"
        // Top layer. NOTE: WlrLayer.Bottom does NOT work here — a Bottom-layer
        // wlr-layer-shell surface with a non-zero exclusiveZone never maps under
        // Hyprland (zero geometry, invisible). So we stay on Top and keep the
        // flyout clear of Caelestia's bar/pop-out region via the `caeBar` left
        // inset instead: the panel simply doesn't overlap that strip, so
        // Caelestia's pop-outs (vol/mic/network/BT + tray menus) render beside/in
        // front of it without any z-order trick (the `order` layerrule is dead on
        // 0.56.2's non-legacy parser anyway).
        WlrLayershell.layer: WlrLayer.Top
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.OnDemand

        // Startup restack DISABLED — replaced by a Hyprland `order = -1` layerrule (see
        // install.sh / hyprland.lua). Caelestia's bar and its pop-out drawers are ONE
        // full-screen surface on the `top` layer, so we must sit BELOW that whole surface
        // for its pop-outs to paint in FRONT of the flyout. Relying on map-order alone was
        // fragile (a reload re-maps the flyout last → back on top → pop-outs hidden); the
        // `order` layerrule pins us under it deterministically. This unmap→remap restack is
        // the old approach, left here disabled purely for easy revert.
        Timer {
            id: restackTimer
            interval: 2500; running: false; repeat: true
            onTriggered: {
                root.remapping = true;
                unmapTimer.restart();
                root.restackCount++;
                if (root.restackCount >= 2) running = false;   // fires at ~2.5s and ~5s
            }
        }
        Timer {
            id: unmapTimer
            interval: 150; running: false; repeat: false
            onTriggered: root.remapping = false
        }

        // --- panel body: square right edge; the two right corners are drawn as concave
        //     fillets (inside PanelBody) so the adjacent desktop appears to have 18px
        //     rounded corners ---
        PanelBody {
            anchors { left: parent.left; leftMargin: Config.caeBar; top: parent.top; bottom: parent.bottom }
            width: Config.panelWidth
            pinned: root.pinned

            // close: fully QUIT the flyout process — not just hide it. Qt.quit() tears
            // the `qs -c openclaw-sidebar` process down cleanly; a stuck panel used to
            // need a PC reboot to clear.
            onQuitRequested: Qt.quit()
            onCollapseRequested: root.shown = false
            onPinToggleRequested: root.pinned = !root.pinned
            // pop the same conversation out to a terminal (CLI), then hide the flyout
            onCliHandoffRequested: {
                Quickshell.execDetached(["alacritty", "--title", "OpenClaw", "-e",
                                         (Quickshell.env("HOME") || "") + "/.local/bin/openclaw-cli-chat.sh"]);
                root.shown = false;
            }
        }
    }
}
