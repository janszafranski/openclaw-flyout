pragma Singleton
// Platform.qml — every compositor/desktop assumption the flyout makes, in one place.
//
// The panel itself is portable: it is a wlr-layer-shell surface, and BOTH Hyprland and
// KWin (Plasma Wayland) implement zwlr_layer_shell_v1, so PanelWindow, exclusiveZone and
// WlrKeyboardFocus.OnDemand all have a real implementation on either. What was NOT
// portable were a handful of hardcoded Hyprland numbers and tool names scattered through
// shell.qml. They now live here and are derived from the running session.
//
// X11 is out of scope on purpose: layer-shell is a Wayland protocol, so there is nothing
// to port to. The panel needs a Wayland session on either desktop.
//
// Every value below can be overridden from
//   $XDG_CONFIG_HOME/quickshell/openclaw-sidebar/platform.json
// so a user on a third compositor can retune without editing QML. See platform.json.example.
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: platform

    // ---- session detection -------------------------------------------------
    readonly property string desktop:    Quickshell.env("XDG_CURRENT_DESKTOP") || ""
    readonly property string runtimeDir: Quickshell.env("XDG_RUNTIME_DIR") || "/tmp"
    readonly property string configDir:  (Quickshell.env("XDG_CONFIG_HOME")
                                          || (Quickshell.env("HOME") + "/.config"))
                                         + "/quickshell/openclaw-sidebar/"

    // HYPRLAND_INSTANCE_SIGNATURE is set by Hyprland itself for every client it launches,
    // so it is a stronger signal than XDG_CURRENT_DESKTOP (which a user can set to
    // anything, and which omarchy leaves as "Hyprland" even under a nested session).
    readonly property bool isHyprland: (Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") || "").length > 0
                                       || /hyprland/i.test(platform.desktop)
    readonly property bool isKde:      /KDE|plasma/i.test(platform.desktop)

    // ---- overrides ---------------------------------------------------------
    // platform.json is optional and may set any subset of the keys below.
    property var cfg: ({})
    FileView {
        id: cfgFile
        path: platform.configDir + "platform.json"
        watchChanges: true
        onLoaded: {
            try {
                var o = JSON.parse(cfgFile.text());
                platform.cfg = (o && typeof o === "object") ? o : ({});
            } catch (e) {
                // Deliberately KEEP the previous cfg. watchChanges fires on truncate as
                // well as on close, so a plain `editor > platform.json` momentarily reads
                // as empty/half-written — dropping the overrides there would relayout the
                // panel twice on every save. A file that stays unparseable just keeps the
                // last good values, and the warning says why.
                console.warn("platform.json is not valid JSON, keeping the previous values:", e);
            }
        }
        onLoadFailed: platform.cfg = ({})   // no override file at all is the normal case
        onFileChanged: reload()
        Component.onCompleted: reload()
    }
    // `cfg` is read inside these helpers, so a binding that calls one still depends on it
    // and re-evaluates when platform.json is loaded or edited.
    function pick(key, fallback) {
        return (platform.cfg && platform.cfg[key] !== undefined) ? platform.cfg[key] : fallback;
    }

    // ---- geometry ----------------------------------------------------------
    // Hyprland insets anchored layer-shell surfaces by general:gaps_out, so the panel is
    // placed 10px inside every anchored edge and wallpaper shows in the gap. shell.qml
    // cancels that with negative margins of this size. KWin does NOT inset layer surfaces,
    // and negative layer-shell margins are not well defined in the protocol — on Plasma
    // this must be 0 or the header strip gets pushed off-screen.
    readonly property int edgeGap: platform.pick("edgeGap", platform.isHyprland ? 10 : 0)

    // Concave corner fillets that make the desktop next to the panel look rounded. The
    // radius has to match the compositor's window rounding or it carves black notches out
    // of nothing: Hyprland decoration:rounding is 18 on omarchy, Plasma's default is 0.
    // 0 disables the fillets entirely (see the Canvas items' `visible` in shell.qml).
    readonly property int scallop: platform.pick("scallop", platform.isHyprland ? 18 : 0)

    // ---- type-to-open interlock -------------------------------------------
    // omarchy/Hyprland-only: the desktop's "type-to-open" binds need to be told when this
    // panel holds the keyboard. Nothing reads the claim file on any other desktop, so skip
    // writing it rather than silently no-op.
    readonly property bool kbClaim: platform.pick("kbClaim", platform.isHyprland)

    // ---- terminal ----------------------------------------------------------
    // Resolved by capability at startup, never by name. $TERMINAL wins; after that we
    // prefer the desktop's own terminal, because that is the one certain to be installed.
    // `exec` is the flag that introduces the program to run — it differs per terminal and
    // getting it wrong silently opens an empty shell instead of the chat.
    readonly property var terminalSpecs: ({
        "konsole":   { title: [],          exec: ["-e"] },
        "alacritty": { title: ["--title"], exec: ["-e"] },
        "kitty":     { title: ["--title"], exec: [] },          // kitty takes the program bare
        "foot":      { title: ["--title"], exec: [] },
        "ghostty":   { title: [],          exec: ["-e"] },
        "wezterm":   { title: [],          exec: ["start", "--"] },
        "xterm":     { title: ["-title"],  exec: ["-e"] }
    })
    readonly property var terminalCandidates: {
        var envTerm = Quickshell.env("TERMINAL") || "";
        var order = platform.isKde
            ? ["konsole", "alacritty", "kitty", "foot", "ghostty", "wezterm", "xterm"]
            : ["alacritty", "kitty", "foot", "ghostty", "wezterm", "konsole", "xterm"];
        return (envTerm.length ? [envTerm] : []).concat(order);
    }

    property string probedTerminal: ""  // first candidate found on PATH, "" until the probe answers
    property string probedPicker: ""
    // True once the probe has answered. Callers that BAKE the result into a file on disk
    // (shortcuts.json) must wait for this, or they persist the wrong terminal.
    property bool ready: false

    // platform.json wins over the probe — the user may have a terminal we do not know, or
    // simply prefer a different one to the desktop default.
    readonly property string terminal: platform.pick("terminal", platform.probedTerminal)
    readonly property string picker:   platform.pick("picker", platform.probedPicker)

    // -e is the most widely understood convention, so an unknown $TERMINAL gets that.
    readonly property var terminalSpec: platform.terminalSpecs[platform.terminal]
                                        || { title: [], exec: ["-e"] }

    // argv that runs `argv` inside the resolved terminal. Empty when no terminal exists,
    // which the caller must treat as "cannot hand off" rather than running it bare.
    function terminalCommand(title, argv) {
        if (!platform.terminal.length) return [];
        var out = [platform.terminal];
        if (title && platform.terminalSpec.title.length)
            out = out.concat(platform.terminalSpec.title, [title]);
        return out.concat(platform.terminalSpec.exec, argv);
    }
    // Same thing as a shell-command PREFIX, for the launcher shortcuts (which are stored
    // as `sh -lc` strings so a user can hand-edit them). "" when no terminal exists.
    readonly property string terminalPrefix: {
        if (!platform.terminal.length) return "";
        return [platform.terminal].concat(platform.terminalSpec.exec).join(" ") + " ";
    }

    // ---- file picker -------------------------------------------------------
    // The correct universal answer is the XDG desktop portal
    // (org.freedesktop.portal.FileChooser). We call the portal BACKENDS directly instead:
    // kdialog is exactly what xdg-desktop-portal-kde shows, and zenity is the GTK
    // equivalent, so the user sees the same native dialog the portal would have raised —
    // without a D-Bus Request/Response round trip that has no reliable client here
    // (Quickshell has no portal binding, and the raw call needs a signal subscription
    // opened before the method call to avoid losing the reply). Set "picker" in
    // platform.json to force one, or to any command that prints paths on stdout.
    readonly property var pickerCandidates: platform.isKde ? ["kdialog", "zenity"]
                                                           : ["zenity", "kdialog"]
    // How the chosen picker separates multiple selections. kdialog --separate-output uses
    // newlines (already the stdout split), zenity packs them onto one line with "|".
    readonly property string pickerSeparator: platform.picker === "zenity" ? "|" : ""
    readonly property var pickerCommand: {
        if (platform.cfg && platform.cfg.pickerCommand)
            return ["sh", "-lc", platform.cfg.pickerCommand];
        if (platform.picker === "kdialog")
            return ["kdialog", "--getopenfilename", "--multiple", "--separate-output",
                    Quickshell.env("HOME") || "/", "--title", "Attach files"];
        if (platform.picker === "zenity")
            return ["zenity", "--file-selection", "--multiple", "--title=Attach files"];
        return [];
    }

    // ---- capability probe --------------------------------------------------
    // One `sh` process at startup resolves both lists: it prints "terminal <bin>" and
    // "picker <bin>" for the first candidate actually on PATH. Cheap, and it is the only
    // honest way to ask "is this installed" — a name is not a capability.
    Process {
        id: probe
        running: true
        command: ["sh", "-lc",
            'first() { k="$1"; shift; for c in "$@"; do [ -n "$c" ] && command -v "$c" >/dev/null 2>&1 && { echo "$k $c"; return; }; done; echo "$k"; }; '
            + 'first terminal ' + platform.terminalCandidates.map(function (c) { return "'" + String(c).replace(/'/g, "'\\''") + "'"; }).join(" ") + '; '
            + 'first picker '   + platform.pickerCandidates.map(function (c) { return "'" + String(c).replace(/'/g, "'\\''") + "'"; }).join(" ")
        ]
        stdout: SplitParser {
            splitMarker: "\n"
            onRead: function (seg) {
                var parts = (seg || "").trim().split(/\s+/);
                if (parts[0] === "terminal") platform.probedTerminal = parts[1] || "";
                else if (parts[0] === "picker") platform.probedPicker = parts[1] || "";
            }
        }
        onExited: {
            platform.ready = true;
            if (!platform.terminal.length)
                console.warn("No terminal found on PATH (tried " + platform.terminalCandidates.join(", ")
                             + ") — the ↗ CLI hand-off is disabled. Set \"terminal\" in platform.json.");
            if (!platform.picker.length)
                console.warn("No file picker found on PATH (tried " + platform.pickerCandidates.join(", ")
                             + ") — 📎 is disabled; drag-and-drop still works.");
        }
    }
}
