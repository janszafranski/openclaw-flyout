// LauncherBar — the bottom strip of app/CLI shortcut buttons, plus the `+` that
// opens the shortcut editor. The list itself is Config.shortcuts.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Bottom bar must be SOLID black (not 80% Theme.colHeader): it's the last strip
// before the screen edge, so any transparency lets the desktop show through
// as a pale band that curves up around the + — reads as a light border.
Rectangle {
    id: launcher

    signal prefsRequested()

    color: Theme.colScallop
    // NO bottomRightRadius: same reason as the header — a radius here notches
    // the corner and exposes bg's 80%-alpha fill as the grey line at the
    // bottom. The external scallop Canvas already rounds the visible corner.
    implicitHeight: Math.max(launchFlow.implicitHeight, 38) + 12

    Flow {
        id: launchFlow
        anchors { left: parent.left; right: addBtn.left; verticalCenter: parent.verticalCenter }
        anchors.leftMargin: 8; anchors.rightMargin: 6
        spacing: 6

        Repeater {
            model: Config.shortcuts
            delegate: Button {
                id: scBtn
                required property var modelData
                required property int index
                readonly property bool hasIcon: modelData.icon !== undefined && ("" + modelData.icon).length > 0
                readonly property bool isTerm: modelData.terminal === true
                onClicked: Config.launch(modelData.cmd)
                ToolTip.text: modelData.label + " — " + modelData.cmd; ToolTip.visible: hovered; ToolTip.delay: 500
                padding: 0
                implicitWidth: 46; implicitHeight: 38
                contentItem: Item {
                    // text fallback for custom shortcuts that have no icon set
                    Label {
                        anchors.centerIn: parent
                        visible: !scBtn.hasIcon
                        text: scBtn.modelData.label; color: Theme.colText; font.pixelSize: 12
                    }
                    // plain GUI icon
                    Image {
                        anchors.centerIn: parent
                        visible: scBtn.hasIcon && !scBtn.isTerm
                        source: scBtn.hasIcon ? "file://" + scBtn.modelData.icon : ""
                        sourceSize.width: 22; sourceSize.height: 22
                        width: 22; height: 22; smooth: true; mipmap: true
                    }
                    // CLI: same icon inside a bordered box that reads as a console
                    Rectangle {
                        anchors.centerIn: parent
                        visible: scBtn.hasIcon && scBtn.isTerm
                        width: 30; height: 26; radius: 4
                        color: "transparent"
                        border.color: Theme.colSubtle; border.width: 1
                        Image {
                            anchors.centerIn: parent
                            source: scBtn.hasIcon ? "file://" + scBtn.modelData.icon : ""
                            sourceSize.width: 15; sourceSize.height: 15
                            width: 15; height: 15; smooth: true; mipmap: true
                        }
                        // tiny prompt glyph in the corner to sell the "terminal" read
                        Text {
                            anchors { left: parent.left; bottom: parent.bottom; leftMargin: 2 }
                            text: "›"; color: Theme.colSubtle; font.pixelSize: 10; font.bold: true
                        }
                    }
                }
                background: Rectangle {
                    radius: 8
                    color: scBtn.down ? Qt.darker(Theme.colAccent, 1.3)
                         : scBtn.hovered ? Theme.colBorder : Theme.colChipBg
                    border.color: Theme.colBorder; border.width: 1
                }
            }
        }
    }

    // add/edit shortcuts — pinned to the right edge of the bar
    Button {
        id: addBtn
        anchors { right: parent.right; verticalCenter: parent.verticalCenter }
        anchors.rightMargin: 8
        implicitWidth: 34; implicitHeight: 34
        padding: 0
        onClicked: launcher.prefsRequested()
        ToolTip.text: "Add / edit shortcuts"; ToolTip.visible: hovered; ToolTip.delay: 500
        contentItem: Label {
            text: "+"; color: Theme.colAccent
            font.pixelSize: 20; font.bold: true
            horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
        }
        background: Rectangle {
            radius: 8
            color: addBtn.down ? Qt.darker(Theme.colAccent, 1.3)
                 : addBtn.hovered ? Theme.colBorder : Theme.colChipBg
            border.color: Theme.colBorder; border.width: 1
        }
    }
}
