// InputBar — the compose row: attachment chips, 📎 picker, prompt box, Send, mic.
//
// Owns the two things that only exist between typing and sending: the attachment
// list and the dictation helper. Both feed the outgoing text, so they belong with
// the box that produces it — Bridge.qml receives one finished string and knows
// nothing about files or microphones.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io

Rectangle {
    id: bar

    // --- inputs ---
    property bool busy: false            // a turn is in flight (input stays live; sends queue)

    // --- outputs ---
    signal sendRequested(string text)
    signal escapePressed()

    color: Theme.colHeader
    implicitHeight: inputCol.implicitHeight + 16

    // --- file attachments (paperclip + drag-and-drop) -----------------------
    // Chosen files are held as absolute paths in `attachments` and shown as chips
    // above the input. On send we fold them into the message text as
    // "[attached: /abs/path]" lines — the agent has full filesystem access here, so
    // a path reference is all it needs to read the file with its own tools (no
    // bridge/protocol change, works for any file type or size). The 📎 button opens
    // the native GTK file chooser (zenity, already present on this box); files can
    // also be dropped straight onto the input area.
    property var attachments: []          // array of absolute path strings
    function addAttachment(path) {
        var p = (path || "").trim();
        if (p.length === 0) return;
        // strip a file:// URI prefix (drag-and-drop hands us URIs) + URL-decode
        if (p.indexOf("file://") === 0) p = decodeURIComponent(p.substring(7));
        // dedupe
        for (var i = 0; i < bar.attachments.length; i++)
            if (bar.attachments[i] === p) return;
        var next = bar.attachments.slice();
        next.push(p);
        bar.attachments = next;
    }
    function removeAttachment(idx) {
        var next = bar.attachments.slice();
        next.splice(idx, 1);
        bar.attachments = next;
    }
    function clearAttachments() { bar.attachments = []; }
    function baseName(p) {
        var s = (p || "").replace(/\/+$/, "");
        var i = s.lastIndexOf("/");
        return i >= 0 ? s.substring(i + 1) : s;
    }
    // zenity prints the chosen path(s) to stdout; --multiple separates with "|".
    Process {
        id: pickerProc
        command: ["sh", "-lc", "zenity --file-selection --multiple --title='Attach files' 2>/dev/null"]
        stdout: SplitParser {
            splitMarker: "\n"
            onRead: function(seg) {
                var line = (seg || "").trim();
                if (line.length === 0) return;
                var parts = line.split("|");
                for (var i = 0; i < parts.length; i++) bar.addAttachment(parts[i]);
            }
        }
    }
    function openPicker() {
        // force a false→true edge (Process.running is edge-triggered, see voiceProc)
        if (pickerProc.running) pickerProc.running = false;
        pickerProc.running = true;
    }

    // --- voice input (dictation) --------------------------------------------
    // The mic button (between the text box and Send) toggles this. When armed we
    // run ~/.local/bin/flyout-dictate, which records from the default source,
    // transcribes locally (whisper.cpp), and prints the text to stdout. We append
    // that text into the input box. Toggling off kills the helper.
    property bool voiceOn: false
    function toggleVoice() {
        if (bar.voiceOn) {
            // stop: killing the process fires onExited, which flips voiceOn off
            voiceProc.running = false;
        } else {
            bar.voiceOn = true;
            // Process.running is edge-triggered; after a hot-reload / restart it can
            // be stuck true (a plain =true is then a no-op that never respawns). Force
            // a false→true edge so the recorder always actually starts.
            if (voiceProc.running) voiceProc.running = false;
            voiceProc.running = true;
        }
    }
    Process {
        id: voiceProc
        // trap 'kill 0': when Quickshell kills this sh, the trap reaps the whole
        // process group (pw-record + whisper) so no orphaned recorder is left
        // holding the capture source — which would make the NEXT mic press record
        // silence. Quickshell doesn't reap grandchildren, so this wrapper must.
        command: ["sh", "-lc", "trap 'kill 0' EXIT INT TERM; flyout-dictate 2>/dev/null"]
        stdout: SplitParser {
            splitMarker: "\n"
            onRead: function(seg) {
                // each line the helper emits is transcribed text -> append to input
                var t = seg.trim();
                if (t.length === 0) return;
                if (input.text.length > 0 && !input.text.endsWith(" ")) input.text += " ";
                input.text += t;
            }
        }
        onExited: function(exitCode, exitStatus) {
            bar.voiceOn = false;
        }
    }

    // --- send ---------------------------------------------------------------
    readonly property bool canSend: input.text.trim().length > 0 || bar.attachments.length > 0

    // Fold any attached file paths into the outgoing message as path mentions.
    // The agent reads them with its own file tools (path-reference delivery).
    // An attachment-only send (no typed text) is allowed.
    function submit() {
        if (!bar.canSend) return;
        var t = input.text.trim();
        if (bar.attachments.length > 0) {
            var lines = [];
            for (var i = 0; i < bar.attachments.length; i++)
                lines.push("[attached: " + bar.attachments[i] + "]");
            t = (t.length > 0 ? t + "\n\n" : "") + lines.join("\n");
            bar.clearAttachments();
        }
        input.clear();
        bar.sendRequested(t);
    }

    ColumnLayout {
        id: inputCol
        anchors.fill: parent
        anchors.margins: 8
        spacing: 6

        // ---- attachment chips (only visible when files are attached) ----
        Flow {
            id: chipRow
            Layout.fillWidth: true
            spacing: 6
            visible: bar.attachments.length > 0
            Repeater {
                model: bar.attachments
                delegate: Rectangle {
                    id: chip
                    required property var modelData
                    required property int index
                    radius: 8
                    color: Theme.colUserBub
                    border.color: Theme.colBorder
                    border.width: 1
                    implicitHeight: 24
                    implicitWidth: chipContent.implicitWidth + 14
                    RowLayout {
                        id: chipContent
                        anchors.centerIn: parent
                        spacing: 5
                        Label {
                            text: "📎 " + bar.baseName(chip.modelData)
                            color: Theme.colText
                            font.pixelSize: 12
                            elide: Text.ElideMiddle
                            Layout.maximumWidth: 220
                        }
                        Label {
                            text: "✕"
                            color: Theme.colSubtle
                            font.pixelSize: 12
                            MouseArea {
                                anchors.fill: parent
                                anchors.margins: -4
                                cursorShape: Qt.PointingHandCursor
                                onClicked: bar.removeAttachment(chip.index)
                            }
                        }
                    }
                }
            }
        }

        RowLayout {
            id: inputRow
            Layout.fillWidth: true
            spacing: 8

            // ---- 📎 attach button (leftmost, just before the prompt box) ----
            Rectangle {
                id: attachBtn
                Layout.preferredWidth: 40
                Layout.preferredHeight: 40
                radius: 10
                color: attachMa.containsMouse ? Theme.colUserBub : "transparent"
                border.color: Theme.colBorder
                border.width: 1
                Label {
                    anchors.centerIn: parent
                    text: "📎"
                    font.pixelSize: 18
                    color: Theme.colText
                }
                MouseArea {
                    id: attachMa
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: bar.openPicker()
                }
            }

            Rectangle {
                Layout.fillWidth: true
                radius: 10
                color: Theme.colInputBg
                border.color: dropArea.containsDrag ? Theme.colAccent : (input.activeFocus ? Theme.colAccent : Theme.colBorder)
                border.width: 1
                implicitHeight: Math.min(Math.max(input.implicitHeight + 14, 40), 160)

                // ---- drag-and-drop: drop files anywhere on the input box ----
                DropArea {
                    id: dropArea
                    anchors.fill: parent
                    onDropped: function(drop) {
                        if (drop.hasUrls) {
                            for (var i = 0; i < drop.urls.length; i++)
                                bar.addAttachment("" + drop.urls[i]);
                            drop.accepted = true;
                        } else if (drop.hasText) {
                            // some sources hand a newline/space list of paths as text
                            var parts = ("" + drop.text).split(/[\r\n]+/);
                            for (var j = 0; j < parts.length; j++) bar.addAttachment(parts[j]);
                            drop.accepted = true;
                        }
                    }
                }

                ScrollView {
                    anchors.fill: parent
                    anchors.margins: 6
                    TextArea {
                        id: input
                        placeholderText: "Message OpenClaw…"
                        placeholderTextColor: Theme.colSubtle
                        color: Theme.colText
                        font.pixelSize: 14
                        wrapMode: TextArea.Wrap
                        background: null
                        selectByMouse: true
                        selectionColor: Theme.colAccent
                        // input stays live even while a turn is in flight; sends queue
                        // Enter sends, Shift+Enter = newline
                        Keys.onPressed: function(ev) {
                            if ((ev.key === Qt.Key_Return || ev.key === Qt.Key_Enter) && !(ev.modifiers & Qt.ShiftModifier)) {
                                bar.submit();
                                ev.accepted = true;
                            } else if (ev.key === Qt.Key_Escape) {
                                bar.escapePressed();
                                ev.accepted = true;
                            }
                        }
                    }
                }
            }

            Button {
                id: sendBtn
                text: "Send"
                enabled: bar.canSend
                onClicked: bar.submit()
                contentItem: Label {
                    text: sendBtn.text
                    color: sendBtn.enabled ? Theme.colOnAccent : Theme.colSubtle
                    font.pixelSize: 13; font.bold: true
                    horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                }
                background: Rectangle {
                    radius: 10
                    color: sendBtn.enabled ? (sendBtn.down ? Qt.darker(Theme.colAccent, 1.2) : Theme.colAccent) : Theme.colBorder
                }
                Layout.preferredHeight: 40
            }

            // ---------- mic / voice-input toggle ----------
            // Rightmost control (after Send). Toggles voiceOn; starts/stops the
            // dictation helper (records -> transcribes -> appends the text into the
            // input box). Mauve + pulsing while armed.
            Rectangle {
                id: micBtn
                Layout.preferredWidth: 40
                Layout.preferredHeight: 40
                radius: 10
                // armed = solid mauve; idle = subtle grey fill so it's
                // clearly visible against the black panel (the emoji glyph
                // renders monochrome here, so the BUTTON must carry the look).
                color: bar.voiceOn ? Theme.colAccent
                       : (micMouse.containsMouse ? Theme.colMicHover : Theme.colMicIdle)
                border.color: Theme.colAccent
                border.width: bar.voiceOn ? 0 : 1
                // Drawn mic glyph (no emoji dependency): a capsule + stand.
                Item {
                    anchors.centerIn: parent
                    width: 18; height: 22
                    property color mc: bar.voiceOn ? Theme.colOnAccent : Theme.colAccent
                    Rectangle {   // capsule (the mic body)
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 0; width: 8; height: 12; radius: 4
                        color: parent.mc
                    }
                    Rectangle {   // arc/stand under the capsule
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 9; width: 14; height: 8; radius: 6
                        color: "transparent"
                        border.color: parent.mc; border.width: 2
                    }
                    Rectangle {   // stem
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 16; width: 2; height: 5; color: parent.mc
                    }
                    Rectangle {   // base
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 20; width: 10; height: 2; radius: 1; color: parent.mc
                    }
                }
                // pulsing while listening
                SequentialAnimation on opacity {
                    running: bar.voiceOn
                    loops: Animation.Infinite
                    NumberAnimation { to: 0.55; duration: 650; easing.type: Easing.InOutQuad }
                    NumberAnimation { to: 1.0;  duration: 650; easing.type: Easing.InOutQuad }
                }
                onVisibleChanged: if (!visible) opacity = 1.0
                MouseArea {
                    id: micMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: bar.toggleVoice()
                }
            }
        }
    }
}
