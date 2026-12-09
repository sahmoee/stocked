# Stocked combined improvement backlog

Baseline: iPhone build 465, commit bde7d98f1448e6770dc95b3d494f6d656e23d862.
C = Claude Code's comparison list; D = Dot's comparison list. The existing feature
is the starting point, not an assumption that it is absent. Keep the signed baseline
untouched, one owner per patch, and separate local QA from phone/TestFlight/public release.

| Order | Scope | Original ideas | Acceptance gate |
|---|---|---|---|
| 1 | Visual regression | C20; D4 | Theme by System Dynamic Type on iPhone/iPad; verify native sheets, geometry, legibility and navigation separately. |
| 2 | Ready to Cook, pantry and shopping | C1–3, C5–6, C16; D1–2, D11–13, D15–16 | Distinguish known shortages from uncertainty, keep late search results stale-safe, add only confirmed shortfalls, and preview/undo exact inventory changes. Show one useful Home recommendation, expiry actions and substitution implications. |
| 3 | Catalogue correctness and recipe privacy | C9–11; D3, D7–8, D19 | Mac publish preview; valid permitted photo; stable IDs and compatible schema; verify upsert/removal and private default against both mobile channels using non-production data. |
| 4 | Intake and shared product quality | C4, C7–8; D5–6, D9 | OCR/manual recovery, low-confidence review, source badges and correction aliases; preview public data and disambiguate barcode/brand/size/variant before merging. |
| 5 | Mac importer throughput | C17–18; D17 | Durable scoped queue checkpoints, per-domain limits and dry-run counts; keyboard-accessible original-vs-parsed review. |
| 6 | Household and offline | C14; D10, D14 | Actor/time and explicit quantity conflict handling; keep saved recipes and cached media viewable offline. |
| 7 | AI spend and controls | C12–13; D20 | Deterministic first, bounded per-task hosted fallback, keyed cache and measured synthetic quality/cost; design any user-facing mode around demonstrable value and privacy. |
| 8 | Native device ergonomics | C15, C19; D18 | iPad landscape layout and resilient Watch steps, haptics and timer; prove offline continuity and replay safety. |

All 40 original entries are mapped. Passing a test for one surface does not close its
entire row. Claude's read-only implementation review called out separate iPad geometry,
settled sheet frames, effective AX5 propagation, pantry uncertainty, exact undo and
legacy catalogue data. Keep pantry and catalogue schemas unchanged unless a slice
demonstrates a migration is necessary.

## Verified working checkpoints

- Visual matrix candidate 79d9d68: 16/16 each on guest iPhone 16e and iPad mini. Settings, Add Widgets, hosted photographed forms and the native palette fixture were covered. The test build is not a new signed release.
- Ready to Cook: confirmed count, uncertainty/mixed-unit cases and construction of a measured grocery draft passed focused independent Swift assertions. The draft never overwrites an existing list row. Ambiguous duplicate lines, unresolved amounts and unconfirmed swaps are not guessed or silently added. Full app, interactive sheet and exact device build verification remain.

- **Follow-up candidate (after 466):** Combined receipt page retry, post-cook pantry preview and guarded undo, household grocery change explanations, and the private product contribution draft without conflicts. All eight touched production Swift files match their reviewed standalone revisions. Swift parsing and six synthetic harnesses passed; exact native iPhone/iPad testing remains pending. The product draft has no submission path. This candidate has not been installed, uploaded, or pushed.


## Build 469 verification (December 9)

- Installed on Key’s iPhone only. No GitHub or TestFlight release for this candidate.
- Both simulators: 65 focused tests, including broader screen capture, Kitchen Transfer, first run/Undo, and previously integrated pantry/receipt/recipe regressions. Standard and large-text Kitchen Transfer snapshots reviewed on both sizes. Signed phone iCloud transfer was not exercised.
- 468 cumulative evidence: 36 additional offline household, merge, fake iCloud transfer, and disk-write recovery tests on each simulator; not a live household sync test. Watch timer policy and nested signature were checked; on-wrist disconnected alerts remain unverified.
- Mac importer recovery reviewed offline; public catalogue parity remains unverified and the public product draft does not submit. Share only after authenticated release-channel, photo-rights, and opt-in checks. Keep this separate from local reliability.
- iPadOS rejected app-requested rotation in the simulator’s current windowing mode. The 1,024 × 744 viewport fixture separately checks Home and Settings reflow only. Actual rotated-device and native sheet placement verification remain open.

- Wide iPad Home and Settings fixture completed without skips. Review caught the hero image taking priority over kitchen counts at the largest text setting; an isolated accessibility fix is in retest. Native rotation is still a separate gate.


### Rotated iPad and accessibility follow-up

- A separate offline XCUITest simulated hardware rotation on the disposable iPad mini. The actual app window reported landscape. Settings opened as a partial sheet over Home, and Close returned to Home at standard and largest system text sizes. The offline test wrapper and UI test target are not part of this release candidate.
- At the largest system text size, visual review found oversized navigation symbols and the guest avatar clipping inside its circle. Icon glyphs now fit their intended slots without capping text labels. Confirmed via the repeated rotated UI check and before/after screenshots; the simulator text setting was restored.
- Real household data and a physical iPad were not used. At maximum system text not all Home counts fit without scrolling on the rotated device; the app continues to prioritize counts over decorative artwork. The wide synthetic fixture is not a promise that all counts fit on hardware.
