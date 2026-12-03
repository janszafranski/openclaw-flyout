pragma Singleton
// Theme — the panel's palette, in one place.
//
// Every colour the flyout paints comes from here, so a retheme is one file and
// there is no second copy of "#cc000000" to forget. The values and the reasoning
// behind the odd ones (why some blacks must be fully opaque) moved here verbatim
// from shell.qml; do not "tidy" an alpha away without reading the comment on it.
import QtQuick
import Quickshell

Singleton {
    // --- palette (Caelestia-ish: AMOLED black + catppuccin accents) ---
    readonly property color colBg:      "#cc000000"   // black @ ~80% — transparent, blur stays off (perf); tune AA in #AArrggbb
    readonly property color colHeader:  "#cc000000"   // match bg alpha
    // scallop fillets must be FULLY opaque — their job is to be a solid black
    // corner-filler. If they inherit colBg's 80% alpha, the desktop behind bleeds
    // through and the concave wedge looks like "a pale curve behind a normal one".
    readonly property color colScallop: "#ff000000"   // solid black, always
    readonly property color colUserBub: "#ff141414"   // near-black so user bubbles stay faintly visible (was navy #cb1e1e2e)
    readonly property color colAsstBub: "#00000000"
    readonly property color colAccent:  "#cba6f7"     // mauve
    readonly property color colText:    "#cdd6f4"
    readonly property color colSubtle:  "#9399b2"
    readonly property color colBorder:  "#ff222222"   // neutral dark grey separators (was navy #2a2a3c)
    readonly property color colInputBg: "#ff000000"   // true black (was navy #b316161f)

    // Ink for text drawn ON the accent colour (enabled Send/Add buttons). Was an
    // inline "#11111b" literal in three places.
    readonly property color colOnAccent: "#11111b"

    // Hover/press tints that were inline literals. Named so the launcher bar, the
    // mic button and the drawer rows can't drift apart.
    readonly property color colRowHover:  "#1affffff"   // drawer row under the cursor
    readonly property color colChipBg:    "#ff141414"   // launcher button / chip fill
    readonly property color colMicIdle:   "#22ffffff"   // mic button at rest
    readonly property color colMicHover:  "#33cba6f7"   // mic button hovered (accent @ 20%)
    readonly property color colDangerBg:  "#ff3a1420"   // hovered "remove shortcut" ✕
    readonly property color colScrim:     "#cc000000"   // preferences overlay backdrop
}
