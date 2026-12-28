# 0034: Show Mac rows flat, like iOS

## Context

The Mac panel drew each snip and clipboard entry on its own raised card, while iOS drew flat rows under a large title. The two apps share row content, list colors and controls, so the cards and the small title were the largest visible difference between them. [ADR 0008](0008-use-native-adaptive-panel-chrome.md) asked for content cards as a separate content surface.

## Decision

Draw saved snips and clipboard entries as flat rows on Mac. Spacing and the leading control separate rows, and a selected row gets a rounded fill, plus an edge with Increase Contrast. This replaces ADR 0008's rule about content cards for these rows. Glass stays on controls and navigation.

Keep the raised card where content needs its own edge: a row being edited in place, drag images, and panel notices.

Title each page with a large title in its list's color, as on iOS. On Mac it shrinks to the compact pinned header once the page scrolls. The header keeps its height so rows don't shift. Both apps darken light list colors in the title to a 3:1 contrast with white. Group headers in Search stay compact.

Match appearance, not interaction. Mac keeps click to select, double-click to edit, keyboard control, its context menus and its denser type and spacing.

## Consequences

New row content should look right without a surface behind it. Row selection depends on the fill alone in the default contrast setting, so a new row state must not use a similar fill.
