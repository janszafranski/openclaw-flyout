// PrefsOverlay — the launcher-shortcut editor, shown as a modal card over the
// whole panel. Reads and writes Config.shortcuts.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

Rectangle {
    id: overlay

    property bool open: false
    signal closeRequested()

    visible: open
    z: 100
    color: Theme.colScrim          // scrim
    MouseArea { anchors.fill: parent; onClicked: {} }   // swallow clicks to the scrim

    Rectangle {
        anchors.centerIn: parent
        width: Math.min(parent.width - 32, Config.panelWidth - 24)
        implicitHeight: prefsCol.implicitHeight + 28
        radius: 14
        color: Theme.colBg
        border.color: Theme.colBorder; border.width: 1

        ColumnLayout {
            id: prefsCol
            anchors.fill: parent
            anchors.margins: 14
            spacing: 10

            Label { text: "Launcher shortcuts"; color: Theme.colText; font.pixelSize: 15; font.bold: true }
            Label {
                text: "Left-click a button to launch. Command runs via sh -lc."
                color: Theme.colSubtle; font.pixelSize: 11
                Layout.fillWidth: true; wrapMode: Text.Wrap
            }

            Repeater {
                model: Config.shortcuts
                delegate: RowLayout {
                    id: scRow
                    required property var modelData
                    required property int index
                    Layout.fillWidth: true
                    spacing: 8

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0
                        Label { text: scRow.modelData.label; color: Theme.colText; font.pixelSize: 13; font.bold: true }
                        Label {
                            text: scRow.modelData.cmd; color: Theme.colSubtle; font.pixelSize: 11
                            elide: Text.ElideRight; Layout.fillWidth: true
                        }
                    }
                    Button {
                        id: delBtn
                        text: "✕"
                        onClicked: Config.removeShortcut(scRow.index)
                        implicitWidth: 30; implicitHeight: 30
                        contentItem: Label { text: delBtn.text; color: Theme.colSubtle; font.pixelSize: 14; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter }
                        background: Rectangle { radius: 6; color: delBtn.hovered ? Theme.colDangerBg : "transparent"; border.color: Theme.colBorder; border.width: 1 }
                    }
                }
            }

            Rectangle { Layout.fillWidth: true; implicitHeight: 1; color: Theme.colBorder }

            // add form
            TextField {
                id: newLabel
                Layout.fillWidth: true
                placeholderText: "Label (e.g. Btop)"
                placeholderTextColor: Theme.colSubtle
                color: Theme.colText; font.pixelSize: 13
                background: Rectangle { radius: 8; color: Theme.colInputBg; border.color: newLabel.activeFocus ? Theme.colAccent : Theme.colBorder; border.width: 1 }
            }
            TextField {
                id: newCmd
                Layout.fillWidth: true
                placeholderText: "Command (e.g. kitty btop)"
                placeholderTextColor: Theme.colSubtle
                color: Theme.colText; font.pixelSize: 13
                background: Rectangle { radius: 8; color: Theme.colInputBg; border.color: newCmd.activeFocus ? Theme.colAccent : Theme.colBorder; border.width: 1 }
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Button {
                    id: addFormBtn
                    text: "Add"
                    enabled: newLabel.text.trim().length > 0 && newCmd.text.trim().length > 0
                    onClicked: { Config.addShortcut(newLabel.text, newCmd.text); newLabel.clear(); newCmd.clear(); }
                    contentItem: Label { text: addFormBtn.text; color: addFormBtn.enabled ? Theme.colOnAccent : Theme.colSubtle; font.pixelSize: 13; font.bold: true; horizontalAlignment: Text.AlignHCenter }
                    background: Rectangle { radius: 8; color: addFormBtn.enabled ? Theme.colAccent : Theme.colBorder }
                    leftPadding: 16; rightPadding: 16; topPadding: 7; bottomPadding: 7
                }
                Item { Layout.fillWidth: true }
                Button {
                    id: closeBtn
                    text: "Close"
                    onClicked: overlay.closeRequested()
                    contentItem: Label { text: closeBtn.text; color: Theme.colText; font.pixelSize: 13; horizontalAlignment: Text.AlignHCenter }
                    background: Rectangle { radius: 8; color: closeBtn.hovered ? Theme.colBorder : "transparent"; border.color: Theme.colBorder; border.width: 1 }
                    leftPadding: 16; rightPadding: 16; topPadding: 7; bottomPadding: 7
                }
            }
        }
    }
}
