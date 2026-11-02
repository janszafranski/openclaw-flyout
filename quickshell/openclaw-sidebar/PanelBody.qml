// PanelBody — everything inside the layer-shell surface: the black panel, its two
// concave corner fillets, the stack of components, and the preferences overlay.
//
// Split out from shell.qml so that (a) shell.qml is only the surface and the IPC,
// and (b) the whole assembly can be instantiated by _LoadCheck.qml — a PanelWindow
// cannot be, because it needs a live wlr-layer-shell compositor.
//
// Purely-internal UI state (is the drawer open? is the editor open?) lives here.
// Anything that means something to the WINDOW — quit, collapse, pin, hand off to a
// terminal — leaves as a signal, so this file never decides what those mean.
import QtQuick
import QtQuick.Layouts

Rectangle {
    id: body

    // --- inputs ---
    property bool pinned: true
    // The agent this panel is talking to. One place, because the multi-agent
    // switcher replaces exactly this (see the "switch the bot" work) — the header
    // already takes it as a plain string.
    property string agentName: "OpenClaw"

    // --- outputs (window-level actions) ---
    signal quitRequested()
    signal collapseRequested()
    signal pinToggleRequested()
    signal cliHandoffRequested()

    // --- internal view state ---
    property bool sessionsOpen: false     // recent-chats drawer open
    property bool prefsOpen: false        // shortcut editor overlay open

    color: Theme.colBg
    // no border: the 1px grey edge showed as a pale line along the bottom/right
    // against the desktop. Shape is defined by the solid bars + scallop fillets.
    border.width: 0

    // top-right concave fillet (rounds the desktop's top-left corner).
    // Runs from the panel's TOP edge (y:0) down through the scallopInset strip
    // to the curve, so no wallpaper shows between the top strip and the arc.
    // Top `scallopInset` px = solid black filler; bottom `scallop` px = the arc.
    Canvas {
        width: Config.scallop; height: Config.scallopInset + Config.scallop
        x: body.width; y: 0
        visible: Config.scallop > 0
        onPaint: {
            var c = getContext("2d");
            c.clearRect(0, 0, width, height);
            c.fillStyle = Theme.colScallop;
            c.fillRect(0, 0, width, height);
            c.globalCompositeOperation = "destination-out";
            // arc centred at the fillet's bottom-right → carves the concave corner
            c.beginPath(); c.arc(width, height, Config.scallop, 0, 2 * Math.PI); c.fill();
        }
    }
    // bottom-right concave fillet (rounds the desktop's bottom-left corner).
    // Runs up to the panel's BOTTOM edge; top `scallop` px = arc, bottom
    // `scallopInset` px = solid filler covering the strip to the edge.
    Canvas {
        width: Config.scallop; height: Config.scallopInset + Config.scallop
        x: body.width; y: body.height - (Config.scallopInset + Config.scallop)
        visible: Config.scallop > 0
        onPaint: {
            var c = getContext("2d");
            c.clearRect(0, 0, width, height);
            c.fillStyle = Theme.colScallop;
            c.fillRect(0, 0, width, height);
            c.globalCompositeOperation = "destination-out";
            c.beginPath(); c.arc(width, 0, Config.scallop, 0, 2 * Math.PI); c.fill();
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 0
        spacing: 0

        Header {
            Layout.fillWidth: true
            title: body.agentName
            sessionsOpen: body.sessionsOpen
            pinned: body.pinned
            busy: Bridge.busy
            elapsed: Bridge.elapsed
            queued: Bridge.pending.length

            onSessionsToggled: {
                body.sessionsOpen = !body.sessionsOpen;
                if (body.sessionsOpen) Bridge.loadSessions();
            }
            onQuitRequested: body.quitRequested()
            onNewChatRequested: body.startNewChat()
            onCollapseRequested: body.collapseRequested()
            onCliHandoffRequested: body.cliHandoffRequested()
            onPinToggled: body.pinToggleRequested()
        }
        // separator under the header — colScallop (solid black) not colBorder:
        // against the black header the grey #222 line read as "a light grey line
        // at the top". Keep the 1px so layout height is unchanged, just invisible.
        Rectangle { Layout.fillWidth: true; height: 1; color: Theme.colScallop }

        SessionsDrawer {
            id: drawer
            Layout.fillWidth: true
            Layout.preferredHeight: drawer.implicitHeight
            open: body.sessionsOpen
            currentSession: Bridge.currentSession
            sessions: Bridge.sessionsModel
            onSessionPicked: function(key) {
                Bridge.switchSession(key);
                body.sessionsOpen = false;
            }
            onNewChatRequested: body.startNewChat()
        }
        Rectangle { Layout.fillWidth: true; height: 1; color: Theme.colBorder; visible: body.sessionsOpen }

        MessageList {
            id: transcript
            Layout.fillWidth: true
            Layout.fillHeight: true
            messages: Bridge.chatModel
            busy: Bridge.busy
            activity: Bridge.activity
        }

        UsageStrip { Layout.fillWidth: true }

        // separator above the input — colScallop (solid black) not colBorder:
        // the grey #222 line read as "a light grey line at the bottom".
        Rectangle { Layout.fillWidth: true; height: 1; color: Theme.colScallop }

        InputBar {
            Layout.fillWidth: true
            busy: Bridge.busy
            onSendRequested: function(text) { Bridge.sendMessage(text) }
            // Escape closes an unpinned (overlay) panel; a pinned one reserves
            // screen space, so collapsing it on a stray Escape would reflow the
            // desktop out from under you.
            onEscapePressed: if (!body.pinned) body.collapseRequested()
        }

        LauncherBar {
            Layout.fillWidth: true
            onPrefsRequested: body.prefsOpen = true
        }
    }

    // ---------- preferences overlay (manage launcher shortcuts) ----------
    PrefsOverlay {
        anchors.fill: parent
        open: body.prefsOpen
        onCloseRequested: body.prefsOpen = false
    }

    function startNewChat() {
        Bridge.newChat();
        body.sessionsOpen = false;
    }

    // Bridge owns the conversation; MessageList owns the viewport. These two
    // connections are the whole contract between them.
    Connections {
        target: Bridge
        // A deliberate action (send / session switch) always follows to the newest message.
        function onFollowRequested() { transcript.toBottom() }
        // A background load only re-pins if the user was already parked at the bottom.
        function onHistoryApplied() { if (transcript.stickToBottom) transcript.toBottom() }
    }
}
