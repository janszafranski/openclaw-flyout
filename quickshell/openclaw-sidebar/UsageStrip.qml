// UsageStrip — Claude plan usage: the glanceable bottom strip and the full
// breakdown panel that expands above it.
//
// Polls `claudebar --json` (pure-bash CLI in ~/.local/bin, reads the logged-in
// `claude` OAuth token) and shows Claude plan usage. Data-only JSON; we paint it
// in our own palette using the gauge stops the CLI hands back.
//
// The poller lives here rather than in Bridge.qml on purpose: this data has
// nothing to do with OpenClaw or the conversation, it is only ever rendered by
// this strip, and nothing else in the panel reads it. Keeping the one consumer
// and the one producer in the same file is what makes the strip removable.
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell.Io

ColumnLayout {
    id: usage

    spacing: 0

    // --- polled state --------------------------------------------------------
    property string cbPlan:    ""      // e.g. "Max 5x"
    property string cbModel:   ""      // background AI model, short form e.g. "Opus 4.8"
    property int    cbSession: -1      // session (5h) used %  (-1 = unknown/not loaded)
    property int    cbWeekly:  -1      // weekly (7d) used %
    property string cbErr:     ""      // non-empty when the CLI reported an error
    property var    cbStops:   []      // [{pct,color}] ramp from the CLI palette
    property var    cbWindows: []      // full windows[] (session, weekly, per-model) for the panel
    property var    cbExtra:   null    // extra_usage object (spend/balance) or null
    property bool   cbExpanded: false  // detail panel open?

    // "2026-09-13T17:10:00Z" -> "resets in 2h 51m" (or "resets in 3d 4h")
    function cbUntil(iso) {
        if (!iso) return "";
        var t = Date.parse(iso);
        if (isNaN(t)) return "";
        var s = Math.max(0, Math.floor((t - Date.now()) / 1000));
        var d = Math.floor(s / 86400); s -= d * 86400;
        var h = Math.floor(s / 3600);  s -= h * 3600;
        var m = Math.floor(s / 60);
        if (d > 0) return "resets in " + d + "d " + h + "h";
        if (h > 0) return "resets in " + h + "h " + m + "m";
        return "resets in " + m + "m";
    }
    // Map a used-% to a colour along the CLI's own gauge ramp.
    function cbColor(pct) {
        if (pct < 0 || !cbStops || cbStops.length === 0) return Theme.colSubtle;
        var c = cbStops[0].color;
        for (var i = 0; i < cbStops.length; i++) {
            if (pct >= cbStops[i].pct) c = cbStops[i].color; else break;
        }
        return c;
    }

    // --- claudebar poller: one-shot `claudebar --json`, parsed on exit ---
    // A one-shot command (not a stream), so we buffer stdout and parse in onExited.
    property string cbBuf: ""
    property bool cbForceRefresh: false
    Process {
        id: cbProc
        command: ["sh", "-lc", usage.cbForceRefresh ? "claudebar --json --refresh 2>/dev/null" : "claudebar --json 2>/dev/null"]
        stdout: SplitParser {
            splitMarker: "\n"          // accumulate all lines; reassemble in onExited
            onRead: function(seg) { usage.cbBuf += seg + "\n"; }
        }
        onExited: function(exitCode, exitStatus) {
            try {
                var j = JSON.parse(usage.cbBuf);
                usage.cbErr = j.error ? String(j.error) : "";
                usage.cbPlan = j.plan || "";
                usage.cbStops = (j.palette && j.palette.stops) ? j.palette.stops : [];
                usage.cbWindows = j.windows || [];
                usage.cbExtra = j.extra_usage || null;
                for (var i = 0; i < (j.windows ? j.windows.length : 0); i++) {
                    var w = j.windows[i];
                    if (w.group) continue;                 // skip per-model rows in the strip
                    if (w.id === "session") usage.cbSession = w.used_pct;
                    else if (w.id === "weekly") usage.cbWeekly = w.used_pct;
                }
            } catch (e) {
                usage.cbErr = "parse";
            }
            usage.cbBuf = "";
            usage.cbForceRefresh = false;   // one-shot: revert to cached poll after a manual refresh
        }
    }
    Timer {
        id: cbTimer
        interval: 90000; repeat: true; running: true    // refresh every 90s while open
        triggeredOnStart: true
        onTriggered: { usage.cbBuf = ""; cbProc.running = true; }
    }
    function refreshNow() {
        usage.cbBuf = "";
        usage.cbForceRefresh = true;
        cbProc.running = true;
    }

    // --- background AI model reader (shown on the strip before the plan) ---
    // The flyout talks to the main OpenClaw agent, whose model is the config default
    // at agents.defaults.model.primary in ~/.openclaw/openclaw.json (e.g.
    // "anthropic/claude-opus-4-8"). We read it once at startup and shorten it to a
    // human label like "Opus 4.8". One-shot; re-run only if the file changes matter.
    Process {
        id: cbModelProc
        running: true
        command: ["sh", "-lc",
            "python3 - <<'PY'\n" +
            "import json,os,re\n" +
            "p=os.path.expanduser('~/.openclaw/openclaw.json')\n" +
            "m=''\n" +
            "try:\n" +
            "  d=json.load(open(p))\n" +
            "  m=(((d.get('agents') or {}).get('defaults') or {}).get('model') or {}).get('primary') or ''\n" +
            "except Exception: m=''\n" +
            "s=m.split('/')[-1]                    # drop provider prefix\n" +
            "s=re.sub(r'^claude-','',s)            # drop 'claude-'\n" +
            "s=re.sub(r'-\\\\d{6,}$','',s)           # drop trailing date id\n" +
            "parts=[w.capitalize() if w.isalpha() else w for w in s.split('-')]\n" +
            "# join a bare version like ['4','8'] with a dot: Opus 4 8 -> Opus 4.8\n" +
            "out=[]\n" +
            "for w in parts:\n" +
            "  if out and out[-1].isdigit() and w.isdigit(): out[-1]=out[-1]+'.'+w\n" +
            "  else: out.append(w)\n" +
            "print(' '.join(out))\n" +
            "PY"]
        stdout: SplitParser {
            splitMarker: "\n"
            onRead: function(seg) { var t = seg.trim(); if (t.length) usage.cbModel = t; }
        }
    }

    // one gauge = label + track + used% text
    component Gauge: RowLayout {
        property string tag: ""
        property int pct: -1
        spacing: 5
        Label { text: tag; color: Theme.colSubtle; font.pixelSize: 11 }
        Rectangle {   // track
            Layout.preferredWidth: 46; Layout.preferredHeight: 6
            radius: 3; color: Theme.colBorder
            Rectangle {   // fill
                height: parent.height; radius: 3
                width: parent.width * Math.max(0, Math.min(100, pct)) / 100
                color: usage.cbColor(pct)
            }
        }
        Label { text: (pct >= 0 ? pct + "%" : "—"); color: Theme.colText; font.pixelSize: 11 }
    }

    // ---------- claudebar detail panel (click strip to expand) ----------
    // Full breakdown: every window (session, weekly, per-model) as a row
    // with a bar, used%, pace indicator and reset countdown; plus the
    // extra_usage (spend / balance) block when the API reports it.
    Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: usage.cbExpanded ? (cbDetailCol.implicitHeight + 12) : 0
        visible: usage.cbExpanded && usage.cbErr.length === 0
        clip: true
        color: Theme.colHeader
        ColumnLayout {
            id: cbDetailCol
            width: parent.width - 28
            x: 14
            y: 6
            spacing: 6
            Repeater {
                model: usage.cbWindows
                delegate: ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 1
                    required property var modelData
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 6
                        Label {
                            // "Session", "Weekly", or "Weekly · Fable" for model rows
                            text: modelData.group ? (modelData.label + " · " + modelData.group) : modelData.label
                            color: Theme.colText; font.pixelSize: 11; font.bold: true
                        }
                        Item { Layout.fillWidth: true }
                        Label {
                            // pace: e.g. "↓ 81% under" (green) or "↑ over" (amber/red)
                            text: modelData.pace ? (modelData.pace.indicator + " " + modelData.pace.ratio_label) : ""
                            color: (modelData.pace && modelData.pace.state === "over") ? usage.cbColor(90) : Theme.colSubtle
                            font.pixelSize: 10
                        }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 6
                        Rectangle {   // track
                            Layout.fillWidth: true; Layout.preferredHeight: 6
                            radius: 3; color: Theme.colBorder
                            Rectangle {   // used fill
                                height: parent.height; radius: 3
                                width: parent.width * Math.max(0, Math.min(100, modelData.used_pct)) / 100
                                color: usage.cbColor(modelData.used_pct)
                            }
                            Rectangle {   // elapsed-time marker (thin line = how far through the window)
                                width: 1; height: parent.height
                                x: parent.width * Math.max(0, Math.min(100, modelData.elapsed_pct)) / 100
                                color: Theme.colText; opacity: 0.5
                            }
                        }
                        Label {
                            text: modelData.used_pct + "%"
                            color: Theme.colText; font.pixelSize: 11
                            Layout.preferredWidth: 30; horizontalAlignment: Text.AlignRight
                        }
                    }
                    Label {
                        text: usage.cbUntil(modelData.reset_at)
                        color: Theme.colSubtle; font.pixelSize: 10
                    }
                }
            }
            // extra_usage: spend this month / prepaid balance / monthly limit
            Rectangle {
                Layout.fillWidth: true; height: 1; color: Theme.colBorder
                visible: usage.cbExtra !== null
            }
            Label {
                visible: usage.cbExtra !== null
                Layout.fillWidth: true
                text: {
                    if (!usage.cbExtra) return "";
                    var e = usage.cbExtra; var parts = [];
                    if (e.spent_label)   parts.push("spent " + e.spent_label);
                    if (e.balance_label) parts.push("balance " + e.balance_label);
                    if (e.limit_label)   parts.push("limit " + e.limit_label);
                    return parts.join("  ·  ");
                }
                color: Theme.colSubtle; font.pixelSize: 10; wrapMode: Text.Wrap
            }
        }
    }

    // ---------- claudebar usage strip ----------
    // Glanceable Claude plan usage: session (5h) + weekly (7d), each a
    // mini bar coloured along the CLI's own gauge ramp. Hidden until first
    // successful poll. Click to expand the full breakdown.
    Rectangle {
        Layout.fillWidth: true
        visible: usage.cbSession >= 0 || usage.cbErr.length > 0
        color: Theme.colHeader
        implicitHeight: 28
        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 14; anchors.rightMargin: 30
            spacing: 10
            // background AI model, shown just before the plan/subscription.
            Label {
                visible: usage.cbModel.length > 0
                text: usage.cbModel
                color: Theme.colText; font.pixelSize: 11
            }
            Label {
                text: usage.cbPlan.length ? usage.cbPlan : "Claude"
                color: Theme.colAccent; font.pixelSize: 11; font.bold: true
            }
            Item { Layout.fillWidth: true }
            Gauge { tag: "5h";  pct: usage.cbSession; visible: usage.cbErr.length === 0 }
            Gauge { tag: "wk";  pct: usage.cbWeekly;  visible: usage.cbErr.length === 0 }
            Label {
                visible: usage.cbErr.length > 0
                text: "usage: " + usage.cbErr
                color: Theme.colSubtle; font.pixelSize: 11; font.italic: true
            }
        }
        // chevron toggle that expands the full breakdown — enlarged so it's
        // an easy tap target (below the MouseArea; z keeps it painted).
        Label {
            anchors.right: parent.right; anchors.rightMargin: 12
            anchors.verticalCenter: parent.verticalCenter
            // closed = up (▴, "click to open upward"); open = down (▾, "click to
            // collapse") — mirrors the real motion of the panel opening/closing.
            text: usage.cbExpanded ? "▾" : "▴"
            color: Theme.colAccent; font.pixelSize: 18; font.bold: true
            z: 1
        }
        // MouseArea declared LAST so it sits above the RowLayout + chevron and
        // actually receives clicks (layout children were eating them before).
        MouseArea {
            anchors.fill: parent
            z: 2
            cursorShape: Qt.PointingHandCursor
            // Click toggles the detail panel; opening it also forces a refresh.
            onClicked: {
                usage.cbExpanded = !usage.cbExpanded;
                if (usage.cbExpanded) usage.refreshNow();
            }
        }
    }
}
