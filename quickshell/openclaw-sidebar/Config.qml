pragma Singleton
// Config — panel geometry knobs and the user's launcher shortcuts.
//
// Two jobs, both "settings" rather than "state":
//
//   1. The compositor-facing geometry numbers (panelWidth, caeBar, scallop,
//      edgeGap, scallopInset). These are the values a port to another compositor
//      has to change, so they live in ONE object instead of scattered across the
//      window code. Every comment explaining *why* a number is what it is came
//      across verbatim — they are the record of what was already tried.
//   2. The launcher shortcut list, persisted as human-editable JSON.
//
// Conversation state (which session is open, the transcript) is NOT here — that
// belongs to Bridge.qml, which owns the data layer.
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: config

    // --- panel geometry ------------------------------------------------------
    property int  panelWidth: 480         // fits 8 launcher buttons + `+` on one row; widen via IPC `widen`
    property int  caeBar: 0               // Left inset for Caelestia's vertical bar. On the Top layer
                                          // Hyprland's exclusive-zone layout ALREADY positions this window
                                          // to the right of Caelestia's reserved bar zone, so no manual
                                          // inset is needed — a non-zero value just paints a dead black
                                          // strip to the LEFT (the ~1cm gap bug). Keep at 0 on Top.
                                          // Drives implicitWidth / exclusiveZone / mask / bg margin.
    property int  scallop: 18             // concave corner radius = Hyprland decoration:rounding
    property int  edgeGap: 10             // = Hyprland general:gaps_out; the negative win.margins
                                          // that cancel the gap make win 2*edgeGap taller than the
                                          // screen, so bg.top sits edgeGap ABOVE the visible top and
                                          // bg.bottom edgeGap BELOW the visible bottom.
    property int  scallopInset: 10        // fillet offset from bg's top/bottom edge. 10 (== edgeGap)
                                          // lands the curves symmetrically: top strip 0-9px, bottom
                                          // strip 1430-1439px, both exactly edgeGap from the true
                                          // corners (confirmed good). LARGER = inward (top down /
                                          // bottom up), smaller = outward. 18 sat top-low/bottom-high.

    // IPC `widen` toggles between the default and a roomier width.
    readonly property int wideWidth: 620
    function toggleWidth() {
        config.panelWidth = (config.panelWidth >= config.wideWidth ? 480 : config.wideWidth);
    }

    // --- launcher shortcuts (buttons under the input; right-click → Preferences) ---
    property var shortcuts: []            // [{label, cmd, icon, terminal}]  cmd runs via `sh -lc`

    // Human-editable JSON on disk so shortcuts survive relaunch and can be hand-tweaked.
    readonly property string configDir: (Quickshell.env("XDG_CONFIG_HOME") || (Quickshell.env("HOME") + "/.config")) + "/quickshell/openclaw-sidebar/"
    // icons live next to this config; terminal:true draws the icon in a "console" box
    readonly property string iconDir: configDir + "icons/"

    FileView {
        id: scFile
        path: config.configDir + "shortcuts.json"
        watchChanges: false
        onLoaded: {
            try {
                var o = JSON.parse(scFile.text());
                config.shortcuts = (o && o.shortcuts && o.shortcuts.length) ? o.shortcuts : null;
                if (!config.shortcuts) config.seedShortcuts();
            } catch (e) { config.seedShortcuts(); }
        }
        onLoadFailed: config.seedShortcuts()
        Component.onCompleted: reload()
    }

    function seedShortcuts() {
        // No native Linux Claude desktop app or `askgpt` binary exist → web app via xdg-open
        // (respects the Floorp default) and tgpt (free, no key) for the GPT CLI.
        config.shortcuts = [
            // GUIs first, then CLIs
            { "label": "Claude GUI",  "cmd": "xdg-open https://claude.ai",   "icon": iconDir + "claude.svg", "terminal": false },
            { "label": "ChatGPT GUI", "cmd": "xdg-open https://chatgpt.com", "icon": iconDir + "openai.svg", "terminal": false },
            { "label": "Jan GUI",     "cmd": "jan",                          "icon": iconDir + "jan.png",    "terminal": false },
            { "label": "NotebookLM",  "cmd": "xdg-open https://notebooklm.google.com", "icon": iconDir + "gemini.svg", "terminal": false },
            // `claude+` = Jan's fish alias; expand it here since the launcher runs via sh, not fish.
            { "label": "Claude CLI",  "cmd": "kitty claude --allow-dangerously-skip-permissions --permission-mode bypassPermissions", "icon": iconDir + "claude.svg", "terminal": true },
            { "label": "AskGPT CLI",  "cmd": "kitty tgpt -i",                "icon": iconDir + "openai.svg", "terminal": true },
            { "label": "Jan CLI",     "cmd": "kitty fish -C 'jan-cli --help'", "icon": iconDir + "jan.png",  "terminal": true }
        ];
        config.saveShortcuts();
    }
    function saveShortcuts() {
        scFile.setText(JSON.stringify({ "shortcuts": config.shortcuts }, null, 2));
    }
    function launch(cmd) {
        if (cmd && cmd.trim().length) Quickshell.execDetached(["sh", "-lc", cmd]);
    }
    function addShortcut(label, cmd) {
        if (!label.trim().length || !cmd.trim().length) return;
        config.shortcuts = config.shortcuts.concat([{ "label": label.trim(), "cmd": cmd.trim() }]);
        config.saveShortcuts();
    }
    function removeShortcut(i) {
        var a = config.shortcuts.slice();
        a.splice(i, 1);
        config.shortcuts = a;
        config.saveShortcuts();
    }
}
