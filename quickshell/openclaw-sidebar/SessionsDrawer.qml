// SessionsDrawer — the ☰ "Recent chats" list that slides under the header.
//
// The rows come straight from the bridge's /sessions, which is the only place that
// decides what counts as a real chat (see isChatSession in openclaw-ai-bridge.js).
// This view applies no filter of its own.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Rectangle {
    id: drawer

    // --- inputs ---
    property bool   open: false
    property string currentSession: ""
    property var    sessions: null          // ListModel of {key, title}

    // --- outputs ---
    signal sessionPicked(string key)
    signal newChatRequested()

    visible: open
    color: Theme.colHeader
    // Grow with the list up to a cap. shell.qml binds Layout.preferredHeight to
    // this, so the height rule lives with the list it measures.
    implicitHeight: open ? Math.min(sessionsList.contentHeight + 46, 300) : 0

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 8
        spacing: 6

        RowLayout {
            Layout.fillWidth: true
            Label { text: "Recent chats"; color: Theme.colSubtle; font.pixelSize: 12; font.bold: true; Layout.fillWidth: true }
            ToolButton {
                id: newChatBtn
                text: "✚ New chat"
                onClicked: drawer.newChatRequested()
                contentItem: Label { text: newChatBtn.text; color: Theme.colAccent; font.pixelSize: 12 }
                background: Rectangle { color: newChatBtn.hovered ? Theme.colBorder : "transparent"; radius: 6 }
            }
        }

        ListView {
            id: sessionsList
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: drawer.sessions
            spacing: 2
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }
            // `model.key` / `model.title` (not `required property`) to keep the
            // role lookup identical to what shipped — this refactor is meant to
            // move code, not change how the delegate binds to the model.
            delegate: Rectangle {
                id: row
                readonly property bool isCurrent: model.key === drawer.currentSession

                width: ListView.view ? ListView.view.width : 0
                implicitHeight: 34
                radius: 8
                color: row.isCurrent ? Theme.colBorder : (sma.containsMouse ? Theme.colRowHover : "transparent")

                Label {
                    anchors.fill: parent
                    anchors.leftMargin: 10; anchors.rightMargin: 10
                    verticalAlignment: Text.AlignVCenter
                    text: model.title
                    color: row.isCurrent ? Theme.colAccent : Theme.colText
                    font.pixelSize: 13
                    elide: Text.ElideRight
                }
                MouseArea {
                    id: sma
                    anchors.fill: parent
                    hoverEnabled: true
                    onClicked: drawer.sessionPicked(model.key)
                }
            }
        }
    }
}
