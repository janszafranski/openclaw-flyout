// MessageList — the transcript, plus the live tool/thinking line under it.
//
// The two belong together: the activity line is the tail of the conversation
// region (it appears where the next reply will land) and both are driven by the
// same in-flight turn. Everything about scroll position lives in here — the rest
// of the panel can only ask for "follow the newest message" (toBottom()).
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ColumnLayout {
    id: transcript

    // --- inputs ---
    property var    messages: null       // ListModel of {role, content}
    property bool   busy: false
    property string activity: ""

    spacing: 0

    // True while the user is parked at the newest message. A background poll may
    // only re-pin when this is already true; an explicit toBottom() forces it.
    property alias stickToBottom: list.stickToBottom
    function toBottom() { list.toBottom() }

    ListView {
        id: list
        Layout.fillWidth: true
        Layout.fillHeight: true
        clip: true
        model: transcript.messages
        spacing: 10
        topMargin: 12
        bottomMargin: 12
        leftMargin: 12
        rightMargin: 12
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        // Pin to the newest message. loadHistory() appends the whole
        // transcript in a tight loop, so a single positionViewAtEnd on
        // countChanged runs BEFORE the variable-height text bubbles have
        // computed their final heights → it lands near the top. Set a
        // "stick to bottom" flag while loading and re-assert the position
        // whenever contentHeight grows (delegates finishing layout) until
        // we're actually at the end. Also honour a user who scrolls up.
        property bool stickToBottom: true
        function toBottom() { stickToBottom = true; Qt.callLater(function(){ list.positionViewAtEnd() }) }
        // Only follow new rows to the bottom if the user is ALREADY at the
        // bottom. If they scrolled up to read history, a background poll
        // that appends rows must NOT re-arm stick-to-bottom and yank them
        // down. toBottom() (called explicitly on send / session switch)
        // still forces stickToBottom=true when we DO want to follow.
        onCountChanged: if (stickToBottom) Qt.callLater(function(){ list.positionViewAtEnd() })
        onContentHeightChanged: if (stickToBottom) Qt.callLater(function(){ list.positionViewAtEnd() })
        onMovementEnded: stickToBottom = (contentY >= originY + contentHeight - height - 40)

        delegate: Item {
            width: ListView.view ? ListView.view.width - 24 : 0
            implicitHeight: bubble.implicitHeight
            property bool isUser: model.role === "user"

            Rectangle {
                id: bubble
                width: Math.min(parent.width, parent.width * 0.92)
                x: isUser ? parent.width - width : 0
                implicitHeight: msg.implicitHeight + 18
                radius: 12
                color: isUser ? Theme.colUserBub : Theme.colAsstBub
                border.color: isUser ? "transparent" : Theme.colBorder
                border.width: isUser ? 0 : 1

                TextEdit {
                    id: msg
                    anchors.fill: parent
                    anchors.margins: 9
                    text: model.content
                    textFormat: TextEdit.MarkdownText
                    color: Theme.colText
                    font.pixelSize: 14
                    wrapMode: TextEdit.Wrap
                    readOnly: true
                    selectByMouse: true
                    selectionColor: Theme.colAccent
                }
            }
        }
    }

    // ---------- live activity (tool/thinking) ----------
    Rectangle {
        Layout.fillWidth: true
        visible: transcript.busy && transcript.activity.length > 0
        color: Theme.colHeader
        implicitHeight: visible ? actLabel.implicitHeight + 12 : 0
        Label {
            id: actLabel
            anchors.fill: parent
            anchors.leftMargin: 14; anchors.rightMargin: 14
            anchors.topMargin: 6;  anchors.bottomMargin: 6
            text: transcript.activity
            color: Theme.colSubtle
            font.pixelSize: 12
            font.italic: true
            // Show up to 3 wrapped lines (was 1 elided line) so long
            // bash commands / status text are actually readable.
            wrapMode: Text.Wrap
            maximumLineCount: 3
            elide: Text.ElideRight
            verticalAlignment: Text.AlignVCenter
        }
    }
}
