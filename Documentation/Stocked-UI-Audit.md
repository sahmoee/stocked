# Stocked UI and interaction audit

Baseline: iPhone/TestFlight candidate 5.0.2 (462), source b6aa8d11.
Run on unsigned, disposable simulators using synthetic fixtures. Do not sign in,
attach a real household, or test destructive confirmation buttons on real data.

## Changes in this candidate
- Settings: preserve existing editable preferences and typography, open a full-width
  iPhone page or a centered iPad sheet, and use one Done control. Replace individual
  heavy cards with readable grouped rows and stable accessibility identifiers.
- Recipe import: route the shortcut to the existing pending-import state, not to an
  unobserved notification. Preserve the current Recipes stack if already selected.
- Pantry search opens the selected item in its existing editor by stable ID;
  if it was removed, Search stays open with an explanation.
- Receipt review: separate selection, name editing, quantity and storage controls.
  Use minimum tap targets and descriptive labels; resolve edits against stable IDs
  so bulk removal cannot redirect them to a neighboring receipt line.

## Coverage ledger
| Surface | Exercise |
|---|---|
| First run | Cold launch, guest path, step navigation, cancel and return |
| Home | Tabs, Daily Brief, quick actions, search, widgets and settings entry |
| Kitchen | Empty/rich lists, zones, add/edit, brand, quantity, scan review and undo |
| Cook | Cook Now/Later, pantry filters, planner, timer and pause/resume |
| Recipes | Search/saved, finder, sites, URL/photo/text imports and AI entry |
| Grocery | Add/edit/check/offline import, organize, store and pantry review |
| Settings | Open on first tap, Done, expand/collapse, detail forms, nested dismissal |
| Accessibility | Small iPhone, iPad regular/compact, dark/light, largest text, Reduce Motion |
| Online/device boundary | Live account and remote services, camera, Watch and sharing: verify separately |

## Findings awaiting runtime verification
- Global Search passes some Grocery and meal results to their tab root
  rather than the tapped record. Recipe results use a detail route.
- Expiry notifications can target a pantry item before the receiver view mounts.
- The Grocery header may crowd its controls at the largest accessibility sizes.

Record each row as passed, reproduced, or not tested; counting rendered views
or checked source call sites is not evidence that every control works.

## Screenshot pass after build 463
Six distinct screens were reviewed; Import from URL and Quick Update each appeared twice.
Use a compact Settings sheet, one small accessible Close action, and System as the only font.
Check Add Item and URL Import fields for inherited/double field styling and minimum tap targets.
Review Quick Update, Add Widgets, and Kitchen Toolbox for themed backgrounds, compact readable rows,
unclipped large text, and preserved actions. Verify the Settings sheet leaves the source visible;
opening/dismissing by itself does not prove the sheet geometry.

### Screenshot batch result
- Offline on iPhone 16e and iPad mini: 49 focused checks passed on each,
  including normalization of saved legacy font choices to System.
- A follow-up Settings geometry check and the actual Home Add Widgets
  presentation passed on both simulators. Reviewed the settled Settings
  captures and the Add Widgets light and dark large-text captures.
- Reviewed hosted captures of Add Item, Quick Update, Import from URL and
  Kitchen Toolbox. These layout checks do not replace real-device,
  keyboard, account, or interaction testing.
- No signed distribution was performed for this batch.

### Tan theme follow-up
The real-device screenshot showed warm ivory Settings sitting over the old
saturated Tan Home canvas. Earlier captures showed the same strong canvas in
Add Widgets, Quick Update, recipe URL import, Toolbox, and Add Item. Keep both
saved light choices, but use linen for Tan, with a warmer elevated canvas and
shared values for in-app and system widgets. Use a single neutral icon treatment
in Settings and always pass the selected canvas to the underlying presentation
host. Verify Settings over the actual Home view, plus the photographed forms
and Add Widgets, in Tan, Pastel, and dark mode.
