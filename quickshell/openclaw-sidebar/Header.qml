// Header — the 48px title strip: drawer toggle, quit, agent name, turn status,
// new chat, collapse, CLI hand-off, pin.
//
// Pure view. It reads the state it displays from properties and reports clicks as
// signals; it never mutates panel state itself, so the window code stays the one
// place that decides what "collapse" or "quit" means.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Solid black (not 80% Theme.colHeader): the header is the top strip against the
// screen edge; at 80% the window/desktop behind bled through as grey.
Rectangle {
    id: header

    // --- inputs ---
    property string title: "OpenClaw"
    property bool   sessionsOpen: false
    property bool   pinned: true
    property bool   busy: false
    property int    elapsed: 0
    property int    queued: 0

    // --- outputs ---
    signal sessionsToggled()
    signal quitRequested()
    signal newChatRequested()
    signal collapseRequested()
    signal cliHandoffRequested()
    signal pinToggled()

    implicitHeight: 48
    color: Theme.colScallop
    // NO topRightRadius: the header sits inside `bg` whose right edge is
    // square; the visible rounded corner is drawn by the external scallop
    // Canvas. A radius here punched an 18px quarter-circle notch out of the
    // header's own corner, exposing bg's 80%-alpha fill behind it = the grey
    // line "at the top, curving to the left". Keep the strip a full square.

    // One header button. Every control in this strip was the same 6 lines of
    // ToolButton boilerplate with a different glyph, size and tint; `iconSize`
    // exists because ❮/❯ render visually chunkier than ✕/✚ at the same pixelSize.
    component HeaderButton: ToolButton {
        id: btn
        property string glyph: ""
        property int  iconSize: 15
        property bool active: false            // accent-tinted (toggle is ON)
        text: glyph
        ToolTip.visible: hovered
        contentItem: Label {
            text: btn.glyph
            color: btn.active ? Theme.colAccent : Theme.colSubtle
            font.pixelSize: btn.iconSize
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }
        background: Rectangle { color: btn.hovered ? Theme.colBorder : "transparent"; radius: 6 }
    }

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: 10
        anchors.rightMargin: 8
        spacing: 6

        // recent chats toggle
        HeaderButton {
            glyph: "☰"; iconSize: 16
            active: header.sessionsOpen
            ToolTip.text: "Recent chats"
            onClicked: header.sessionsToggled()
        }
        // close: fully QUIT the flyout process — not just hide it.
        // (Placed next to the hamburger by request. Qt.quit() tears the
        //  qs -c openclaw-sidebar process down cleanly; a stuck panel used
        //  to need a PC reboot to clear.)
        HeaderButton {
            glyph: "✕"
            ToolTip.text: "Quit flyout (fully close the process)"
            onClicked: header.quitRequested()
        }
        Rectangle { width: 8; height: 8; radius: 4; color: Theme.colAccent }
        Label {
            text: header.title
            color: Theme.colText
            font.pixelSize: 15
            font.bold: true
            Layout.fillWidth: true
        }
        Label {
            visible: header.busy
            text: "thinking… " + header.elapsed + "s" + (header.queued > 0 ? " · " + header.queued + " queued" : "")
            color: Theme.colSubtle
            font.pixelSize: 12
        }
        // new chat
        HeaderButton {
            glyph: "✚"
            ToolTip.text: "New chat"
            onClicked: header.newChatRequested()
        }
        // collapse: tuck the flyout away (reopens on the same chat; stays pinned so re-show reserves space)
        // ❮ (U+276E) renders visually chunkier than the ↗ arrow at the same
        // pixelSize, so use 13 (not 16) to make the chevron LOOK the same size.
        HeaderButton {
            glyph: "❮"; iconSize: 13
            ToolTip.text: "Collapse (reopen with the toggle)"
            onClicked: header.collapseRequested()
        }
        // pop the same conversation out to a terminal (CLI), then hide the flyout
        // ❯ (U+276F) matches the ❮ collapse chevron; pixelSize 13 keeps them the same visual size.
        HeaderButton {
            glyph: "❯"; iconSize: 13
            ToolTip.text: "Continue in terminal (CLI)"
            onClicked: header.cliHandoffRequested()
        }
        // pin
        HeaderButton {
            glyph: header.pinned ? "📌" : "📍"
            active: header.pinned
            ToolTip.text: header.pinned ? "Pinned (reserving space)" : "Floating (overlay)"
            onClicked: header.pinToggled()
        }
    }
}
