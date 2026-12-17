# StashApp on the iPhone Duo

The same rules as MailHub's iPhone Duo design (decided 2026-12-16), applied to StashApp.

| Screen | Size (points) | Layout |
|---|---|---|
| Flat iPhones | at most 440 on the short side | the normal iPhone layout |
| Duo folded, outer screen | 466 × 678 | exactly like a flat iPhone: Liquid Glass tab bar at the bottom, toolbars at the top |
| Duo unfolded, inner screen | about 669 × 951 | the same app; the system puts the tabs and every toolbar button in the bar on the right, below the camera |

1. **Menus are always standard.** Tabs are `Tab` items in the one `TabView` (`RootView.tabs`); actions are toolbar
   items. Never draw a tab bar or a row of menu buttons by hand. Every toolbar button is a titled
   `Label("Sort", systemImage: …)`, never a bare `Image`. Don't opt out of the vertical bar.
2. **The outer screen is a flat iPhone.** Pushed pages keep their back button and the system's edge swipe.
3. **Keep content clear of the bar, the camera and the fold.** Interactive content stays in the safe area; only
   backgrounds ignore it. The player's controls are page content and stay in the player.
4. **Folding keeps your place.** One view tree on every screen (never a different layout by size). The chosen tab
   and each tab's open pages live in `AppModel` (`tab`, `paths`).
5. **Unfolding** plays the open-out animation and the crease light (`unfoldAware()` in `Core/ScreenLayout.swift`),
   not at launch and not with Reduce Motion. Folding has no effect of ours.
6. **Look:** the system's look (CardDesign); grids are adaptive, so the inner screen shows more columns at the
   same type sizes.

The vertical bar needs the Xcode 27.1 SDK or later: CI builds on the `xcode-27` runner. Tell the inner screen from
the others by window size (`ScreenKind`, short side ≥ 560 pt), never by model or orientation.
