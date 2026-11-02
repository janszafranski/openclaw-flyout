// _LoadCheck — dev-only load check for every component in this directory.
//
// `make check` runs this headless via tools/qml-load-check.sh, which fails the
// build on any QML warning or error.
//
// It exists because QML has no compiler: a typo'd property, a stale singleton
// reference or a missing import in a component that only appears when the drawer
// is open is otherwise not found until that moment, at runtime, on your desktop.
// (`qmllint` is no help — with no qmldir module it cannot resolve the local types
// and silently exits 0 even on `Rectanglee {}`.) Instantiating everything once,
// with enough model data that the delegates actually run, is the check that has
// teeth.
//
// shell.qml itself can't be loaded here: its PanelWindow needs a live Wayland
// compositor with wlr-layer-shell, which the offscreen platform and CI do not
// have. That is exactly why PanelBody.qml is a separate file — the whole panel
// assembly below the surface IS checked, and what shell.qml still owns is ~40
// lines of PanelWindow properties and the IPC handler.
//
// It is NOT part of the panel. install.sh deletes it from the deployed copy.
//
// Underscore-prefixed on purpose: QML component names must begin with an
// uppercase letter, so `_LoadCheck` can never be referenced as a type by mistake.
import QtQuick
import Quickshell

ShellRoot {
    id: root

    Window {
        width: Config.panelWidth
        height: 900
        visible: true

        // The real assembly, wired exactly as shell.qml wires it.
        PanelBody {
            id: bodyUnderTest
            anchors.fill: parent
            pinned: true
            // Open both overlays so the drawer and the shortcut editor — the two
            // parts a user can go weeks without touching — are instantiated too.
            sessionsOpen: true
            prefsOpen: true
        }
    }

    // The usage strip's detail panel repeats over whatever `claudebar --json`
    // returned, which on a machine without claudebar is nothing — so that delegate
    // would never be created inside the assembly above. Load a second, standalone
    // strip with fixture data to cover it. (Fixtures belong here, not in
    // UsageStrip.qml: production code should not carry test hooks.)
    Window {
        width: Config.panelWidth
        height: 300
        visible: true
        UsageStrip {
            id: usageWithData
            width: parent.width
            cbExpanded: true
        }
    }

    // Feed the list delegates real rows: an empty model creates no delegates, so
    // without this the delegate bodies would never be checked.
    Component.onCompleted: {
        usageWithData.cbStops = [{ "pct": 0, "color": "#a6e3a1" }, { "pct": 80, "color": "#f38ba8" }];
        usageWithData.cbWindows = [{
            "id": "session", "label": "Session", "group": "", "used_pct": 42,
            "elapsed_pct": 55, "reset_at": "2030-01-01T00:00:00Z",
            "pace": { "indicator": "↓", "ratio_label": "81% under", "state": "under" }
        }, {
            "id": "weekly", "label": "Weekly", "group": "Fable", "used_pct": 7,
            "elapsed_pct": 30, "reset_at": "2030-01-08T00:00:00Z", "pace": null
        }];
        usageWithData.cbExtra = { "spent_label": "$1.00", "balance_label": "$2.00", "limit_label": "$3.00" };
        usageWithData.cbSession = 42;
        usageWithData.cbWeekly = 7;
        usageWithData.cbPlan = "Max 5x";
        usageWithData.cbModel = "Opus 5";
        Bridge.chatModel.append({ "role": "user",      "content": "load check" });
        Bridge.chatModel.append({ "role": "assistant", "content": "**bold** reply" });
        Bridge.sessionsModel.append({ "key": Bridge.defaultSession, "title": "a chat" });
        settle.start();
    }
    Timer {
        id: settle
        interval: 600; repeat: false
        onTriggered: {
            console.log("_LoadCheck: all components instantiated");
            Qt.quit();
        }
    }
}
