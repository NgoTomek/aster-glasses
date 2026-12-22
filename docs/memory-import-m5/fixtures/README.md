# Memory import M5 fixtures (owner P6)

All synthetic: "Northbridge University", its buildings, modules, café and student are invented.

- `make_timetable_fixture.py` writes every fixture and its `*.truth.json` (SPEC §9.1). The revision 1 files
  (`timetable_v1*`, `timetable_v2*`) are kept byte for byte unless `--legacy`. `--truth-only` needs no Pillow;
  `--check-truth` exits 1 when a truth / `.ics` / login file differs from the code.
- `reference_resolver.py` is the reference for the Swift `ScheduleResolver`, `ScheduleQueryParser`,
  `ScheduleNoteLink` and the dashboard part of `UpcomingSource`. Its docstring lists the rules a port must copy
  exactly (floor division, positive modulo, sort key, hedge precedence, note link, 10-minute Now rule, merged cap,
  parser). `--check` exits 1 when `scenarios.json` is stale.
- `scenarios.json` (version 2) = `{set_library, scenarios, parser, times, note_values}`. Sets are in the phone's
  field names (`ScheduleSet` / `ScheduleEntry`, weeks as `[[lo, hi]]`); every occurrence in an answer carries
  `start, end, title, short_title, location, source, hedged, reason, note, in_calendar, all_day`; every answer has
  `no_end_date`. S1-S10 give the same start/end/title/location/source answers as revision 1.

| Fixture | Truth | Tests |
|---|---|---|
| `timetable_v1.png` / `.pdf` / `_photo.jpg`, `timetable_v2.png` | `timetable_v1/v2.truth.json` | easy case, replace |
| `tt_scientia_grid.png` | yes | days as rows, merged spans, "Wks 9–19", week 1 derived (10 Aug 2026) |
| `tt_gridlines_only.png` | yes | no printed times (`time_printed: false`) |
| `tt_offset_starts.png` | yes | :05 / :10 starts |
| `tt_ampm.png` | yes | 12-hour times |
| `tt_week_ab.png` | yes | Week A / B cycle, no anchor |
| `tt_programme_parallel.png` | yes | Lab Group A/B/C, 40 entries |
| `tt_weekly_pages.pdf` | yes | 12 dated pages × 15 classes → 16 weekly entries |
| `tt_app_day.png`, `tt_app_3day.png` | yes | single-day rule (dated entries) |
| `tt_dark.png`, `tt_rotated.pdf` (`/Rotate 90`) | yes (= v1) | dark mode, rotation |
| `tt_weeks_dates.png` | yes | date-range weeks column |
| `tt_large_rota.pdf` | yes | 130 dated shifts, 6 pages, overnight shifts |
| `tt_split_a.png` + `tt_split_b.png` | yes | union, not replace |
| `tt_v1.ics` | `tt_v1.ics.truth.json` (every occurrence, 16 weeks) | phone iCal parser |
| `tt_login.html` | `tt_login.preprocessed.json`, `tt_login.truth.json` | `needsSignIn` |
