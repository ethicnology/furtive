# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.5.0] - 2026-12-29

### Added
- **A basemap without an API key.** Light and Dark vector maps, fonts and sprites load from [one host](https://maps.bullbitcoin.com/styles). Fonts and sprites no longer make separate requests to `protomaps.github.io`. Default builds no longer require a `PROTOMAPS_KEY`.
- **Directions in the live-share viewer.** On Android and iOS, open the last known position in an external maps app.

### Changed
- **Map tiles are on by default.** The app requests the areas you view from `maps.bullbitcoin.com`. Switch off “Map tiles” in Settings → Preferences to switch immediately to a blank map with no tile requests.
- **Download offline areas again** if they were saved under 1.4's Protomaps style URL. Those downloads are tied to the old style, not the new basemap.
- Distributors can still set `PROTOMAPS_URL` to a custom style URL, with `PROTOMAPS_KEY` if needed, or set `PROTOMAPS_URL=none` for a tileless build.
- **The live-share web viewer now uses vector maps.** The public viewer draws Protomaps tiles from `maps.bullbitcoin.com`; the track still works with the map off or unavailable. Self-hosters must replace raster tile URLs with Protomaps-compatible `.mvt` tiles.
- **New live shares use three independent relays by default.** The app uses `relay.primal.net`, `nostr.hifish.org`, and `nostr.data.haus`; `nos.lol` was dropped because it limits daily writes per IP. Existing links keep their original relays.

### Fixed
- **Live Share keeps using relays that offer optional authentication.** The app and viewer no longer mistake a NIP-42 challenge for a refusal.
- **Live positions stay publishable at full sensor precision.** The app rounds values only for sharing and omits unusable altitude or accuracy readings without losing the position.
- **The viewer catches up after a long absence.** Returning to the tab refreshes live updates without interrupting a relay's retry delay.
- **Ending a live share waits briefly for relay confirmation of the final update and snapshot.** A viewer opening the link later can see where the share ended when a relay stored the snapshot.
- **The viewer fits better in landscape.** Controls respect the screen's safe areas without squeezing the map unnecessarily.
- **Undo remains available after opening the Android notification shade.** Returning to the activity list no longer dismisses the pending Undo.
- **GPX imports keep their track distance when reopened.** Tracks with missing or implausible elevation readings can still be imported.
- **Undo restores the saved activity and its statistics.** A renamed recording keeps its name, and a stopped recording does not come back as ongoing.
- **Live Share keeps working after a binary relay message.** The app and viewer ignore the message, and the viewer cancels oversized map tile downloads.
- **Continue works after restoring a required permission.** If preferences cannot be read, the permissions screen shows the error and lets you try again.
- **A recording in progress cannot be deleted.** Stop the recording before deleting the activity.
- **Re-sharing an expired or replaced link no longer sends a link silently.** The app returns to the share dialog, where starting a new share is an explicit choice.
- **Switching share links in the same tab loads the new track.** Finished shares stop listening to relays after allowing the final snapshot to arrive.
- **Offline map storage errors are visible.** Failed refreshes, deletions and cache clears no longer go unreported.
- **Deleting a kept map area asks for confirmation.**
- **Deleting a kept map area no longer stops when part of it is already gone.** The rest of the area is removed on the first attempt.
- **Fixed missing progress reports for offline downloads on Android.** If a download stops making progress or ends incomplete, the app shows an error and lets you start it again.
- **Temporary action messages expire.** Activity deletion offers Undo for six seconds, and the live-share reminder offers Stop for ten seconds.
- **Pausing freezes the shared location.** Live Share shows the last active position instead of positions recorded during the pause. The recorder also checks fixes delivered after resume to keep late pause fixes out of the share, active statistics and GPX export.
- **Stopping Live Share cancels a pending password.** Ending a recording or stopping a share while Argon2id is still deriving the password cancels the share rather than leaving it armed for the next recording. Stopping blocks concurrent GPS fixes immediately and limits how long the final flush can take.
- **Live Share expires after 12 hours even without a new GPS fix.** This also applies when the recording is paused or when the share is still waiting for a recording to start.
- **The browser viewer can start without a map.** Switch the viewer to “Map off” before the first fix and it still draws the track as soon as its data arrives.

### Security
- **Only the live map can appear over the Android lock screen.** This requires an ongoing recording and the `showOnLockScreen` preference, and still works while paused. Unlock to leave the live map; stopping while locked saves the recording without opening its details.
- **Custom basemap keys are encoded in style URLs and redacted from style validation errors.**
- **Live Share and its viewer bound untrusted input and retry delays.** Raw URL fragments and relay rejection messages have size limits; WebSocket connection timeouts and relay reconnect backoffs are bounded.
- **iOS backups exclude whole directories.** The app marks `Documents` and `Library/Application Support` as excluded at their roots rather than excluding individual files. This covers SQLite databases and their journals and sidecars, logs and offline map areas. Failures to apply the exclusion are logged.
- **Deleting an activity clears freed SQLite data.** The activity database enables `PRAGMA secure_delete = ON` on each connection to zero freed B-tree pages instead of leaving the old data in them.
- **GPX imports have explicit bounds.** The reader enforces a 10 MiB limit as it streams the file, a 200,000-point limit, and bounds on XML depth and metadata lengths.

### Internal
- **Toolchain and dependencies:** Flutter 3.50.4 (Dart 3.14.4), Gradle 9.5.0, Android Gradle Plugin 9.3.1, Kotlin 2.4.20 and MapLibre Native Android 13.5.5. Updated Drift to 2.36 with SQLite 3.55, Geolocator to 14.2, XML to 7.4, HTTP to 1.7 and Analyzer to 14.8. Kept `maplibre` at 0.3.5 with Android pin `9a0a57`, and `permission_handler` at 12.0.3.
- Android command-line tools are verified against SHA-256 before use. Container and devcontainer build contexts are hardened, and the Pages viewer build and deploy run as separate jobs so only the deploy job has publishing permissions.

## [1.4.0] - 2026-10-21

### Added
- **Offline maps.** Keep the area around you — 10 to 100 km, in tens — so the
  map still works where there is no signal. Settings → Offline maps. The card
  states the exact tile count before anything is fetched, because the count is
  geometry; bytes are reported as they arrive rather than predicted, since the
  same tile measured 1.1 KB over open country and 11 KB over Paris.

  A radius becomes the rectangle around it, which covers 1.27 times the disc —
  the surplus is accepted rather than paid for with a request per shape.

  Keeping a whole country was built and then dropped before release. A country
  was kept as the box around its main landmass, and the arithmetic does not
  survive contact with the list: of 174 countries, 139 exceed 84,000 tiles at
  z10-15 and 126 exceed the 181,080 of the largest region ever downloaded to
  completion here. Russia is 180 million tiles — 434 GB at the density measured
  in open country. Luxembourg, the one that was tested, is the smallest of the
  174.

  The radius reaches 100 km rather than 50 because the ceiling was never about
  the map. `maplibre_android` 0.3.5 released the JNI references from every
  download status event into an `Arena` that had already closed, overflowing the
  51,200-entry global reference table and aborting the process after roughly 20
  and 28 minutes of cumulative downloading. MapLibre's 6,000-tile cap is Mapbox
  heritage and does not apply — a single 150 km region downloaded all 181,080 of
  its tiles and reported complete. The leak is fixed in the vendored fork (see
  Internal), so cost is now the only limit. A 100 km radius was downloaded to
  completion over open country at 45°N: 73,066 tiles in twenty minutes, 151.9 MB
  fetched, 195 MB on the device. The count varies with latitude, and over a
  dense city the same tiles cost roughly ten times the bytes.
- **What each kept area cost.** Tiles and megabytes per area, and a running
  total for the device. An area that was cut short says how far it got as a
  percentage; asking for it again finishes it from the tiles already stored,
  because the renderer has no resume and starts a second region that reuses them.

  Bytes are reported as they arrive rather than predicted. The tile count is
  exact — it is geometry — but at the same radius and nearly the same count,
  1,331 tiles against 1,313, Paris costs eight times what rural Quebec does.
- **An ambient cache worth 1 GB.** The map you merely looked at is kept too, and
  can be thrown away on its own without touching the areas you chose to keep.
- **Configurable distance markers.** The interval along a route is yours to set,
  or to switch off (Settings → Preferences).
- **Undo on a deleted activity.** The confirmation dialog was the only thing
  between a mistap and losing a recording. The snackbar now offers to put it
  back, with its own id and its points, in one transaction.
- **The changelog can be reopened.** A row in Settings opens the whole archive.
  It used to be shown once by the startup gate and never again, so dismissing it
  was the only thing standing between a user and never learning what changed.

### Fixed
- **A phone left standing no longer accumulates distance.** GPS drift was being
  integrated as movement; a stationary recording now reads zero instead of
  inventing metres.
- **Elevation counts confirmed climbs** instead of rounding every reading to ten
  metres, so small hills stop vanishing and flat ground stops gaining.
- **Location services being off is reported.** The map said nothing and waited
  forever. It now says so, offers to open the system setting, and resumes
  tracking by itself once they return.
- **Four actions left the title no room.** An `AppBar` gives its title whatever
  the actions leave, and four of them left about 110dp on a 360dp screen: a
  renamed activity read "Sorti…". On a 411dp screen the same name fits at the
  system font size and is cut one notch up the accessibility slider — and
  Flutter clamps an `AppBar` title's text scale at about 1.34, so that notch was
  already the worst case. Share stays an icon; rename, export and delete moved
  into an overflow menu.
- **Naming an activity cost it its date.** The name took the card's only line,
  so two activities with the same name — a recording and the GPX it was exported
  and re-imported as — were one indistinguishable row above another.
- **The map credit was under the statistics button.** The map port moves its
  attribution badge to whichever bottom corner the controls do not occupy, which
  has nothing to offer a full-width button: it takes both. ODbL 4.3 asks for
  credit that is visible, so the button moved to its own strip.
- **An outage no longer throws away a cached map**, and a connection lost
  mid-response is now an outage like any other rather than a half-read style.
- **The tile API key is redacted** in the one error path that did not build its
  message through the redacting helper.
- **Half the offline screen, and all the recording and statistics copy, shipped
  in English.** Forty keys carried the English source as their value — all of
  them in eighteen locales, most of them in five more. Key parity passed
  throughout, because the text had been copied in rather than left out.
- **A live share said it was reconnecting before it had ever connected**, and
  handed over a link without saying nothing was published yet. Zero connected
  relays covered both a share that was live a moment ago and one nothing had
  ever answered; the link is minted on the device, so it can be sent while no
  relay holds it and opens on a blank viewer.
- **Short and narrow screens.** The setup steps and the settings screens stay
  usable when they are cramped.

### Changed
- **Stopping a recording draws its hold progress above the thumb** instead of
  under it, where the thumb covered it.
- **An activity's management actions moved behind an overflow menu.** See the
  title fix above.

### Internal
- **The repository is a Dart pub workspace.** The application was one package
  with a `core/` directory; it is now thirteen modules and two apps, with
  declared boundaries, a dependency-graph check and every task orchestrated by
  Melos. `core/` is gone. The web viewer moved under `apps/`.
- **Flutter 3.47.6**, up from 3.44.9, which also lifted the analyzer-13 wall.
- **Schema v10**, aggregating the revisions that were in flight into the single
  next one. Settings moved to a database of their own, new at v1.
- **`maplibre_android` is pinned to a fork** carrying the JNI fix, submitted
  upstream as josxha/flutter-maplibre#584. A pinned git dependency rather than a
  vendored copy: the package is 4.4 MB, 4.3 MB of which is one generated
  bindings file of 132,126 lines. The pin is removed the day the fix reaches a
  release.
- **The live-share viewer origin is compiled in.** `SHARE_VIEWER_URL` had no
  default, so a build without the define shipped with live sharing silently
  absent — nothing failed and nothing was logged. The origin is the one part of
  a share link that can never change, so it now sits beside the relay default.
- Test suite: 318 in the application and 377 across the modules and the viewer.
  Line coverage of the workspace is 79.2%, against a floor ratcheted to 78%.

## [1.3.0] - 2026-08-19

### Added
- **End-to-end encrypted live sharing.** While recording, share a browser link
  that follows the accepted trace through anonymous Nostr relays. Every share
  uses an ephemeral identity and NIP-44 v2 encryption; the key remains in the
  URL fragment, an optional password is sent separately, and stopping the
  recording stops publication. A lightweight Dart Web + Leaflet viewer verifies
  event signatures, rejects stale positions and bootstraps late joiners from a
  fixed-size ten-minute encrypted snapshot.

  The link can be created before starting the activity: it waits, then follows
  the first recording that begins. When that recording ends, the viewer is told
  so explicitly and shows `ENDED`, instead of leaving a watcher guessing whether
  the phone simply lost signal.
- **Activity profiles.** Furtive is no longer implicitly a running app: pick
  what you are about to do — walk, run, bike, drive, swim, fly or another
  activity — from the record screen, next to Start. The last choice is
  remembered, so the common case costs no interaction.

  The type is not a label. It sizes the GPS sampling interval, the horizontal
  accuracy tolerance, the implied-speed ceiling, and the iOS Core Location
  activity type, and it is stored on the activity so a later preference change
  cannot retroactively restate what an old recording meant.

  The list deliberately starts short. `Other` uses a permissive profile for
  activities that do not yet deserve their own label, while new labels can be
  added later without rewriting existing database rows.
- **Map controls can move to the left**, for left-handed use. Every control
  touched mid-activity lives in that column, one-handed and often while
  moving. The attribution badge moves to the opposite corner with it — it is
  legally required to stay visible and the button column had already covered
  it once. The preference is phrased as the default-on direction — "Map
  controls on the right" — so the common case reads as the enabled state.
- **The location puck is drawn by the app, from the position the app
  actually trusts.** Previously it came from MapLibre's native
  LocationComponent, which ran a *second* location engine: a
  `PRIORITY_HIGH_ACCURACY` request at a hardcoded 750 ms that also subscribed
  to Android's `network` provider — wifi and cell positioning, tens to
  thousands of metres out — and never passed through the app's quality filter.

  The result was visible on screen: Follow centred the camera on the filtered
  fix while the dot wandered off on a wifi-derived one. The plugin exposes no
  way to point that engine at our own stream, so the component is gone. The
  puck now reads the same value the Follow button does, which makes the two
  incapable of disagreeing.

  It shows a plain dot at a standstill and a chevron along the direction of
  travel once moving, since a course over ground derived from no movement is
  meaningless. The accuracy circle is drawn as a real polygon in metres rather
  than MapLibre's pixel-radius circle, which is only correct at one zoom level.
  Being a Flutter widget, it also renders identically on iOS, where the native
  component ignored most of its options.

  Android device orientation now comes from the fused rotation-vector sensor,
  corrected to true north. The puck no longer interpolates between GPS fixes.
- **Recording detail** (precise / balanced / endurance) scales the sampling
  interval around whatever the chosen activity already implies. Expressed as
  an intent rather than a number of seconds on purpose: iOS exposes no
  interval knob at all and Android's is a *requested* rate, so a literal
  "every N seconds" field would promise something neither platform delivers.

### Fixed
- **A car above 126 km/h recorded nothing at all.** The quality gate rejected
  any fix implying more than 35 m/s, and — by design, to avoid chaining off an
  untrusted fix — a rejection did not advance the comparison anchor. Above
  that speed every subsequent fix was therefore measured against an
  ever-more-distant point and kept failing, so the trace froze at the last
  accepted position until the vehicle slowed below 126 km/h. A legal French
  motorway speed is 130.

  Three changes, not one. Ceilings now come from the activity. Reported
  accuracy is subtracted before judging speed, so two vague fixes of a
  stationary phone stop looking like a teleport. And no rejection is permanent
  any more: after a few consecutive suspicions the filter accepts and
  re-anchors, so even a wildly wrong profile degrades the trace instead of
  erasing it.
- **Dropped fixes are logged with a reason.** They were discarded silently,
  which made "the filter is rejecting everything" (urban canyon, wrong
  profile) indistinguishable from "the foreground service died" — the single
  biggest obstacle to explaining a hole in a recorded trace after the fact.
- **iOS was told every activity was a workout.** `ActivityType.fitness` was
  hardcoded, including for vehicles and boats; Core Location now gets the
  right hint per profile.
- The stream-stall watchdog derived "no fix for 20 s" from the old hardcoded
  5 s cadence. It now scales with the active profile's interval, so a sparse
  profile is not mistaken for a dead service and torn down in a loop.
- **Resuming a killed recording could misread the pause state.** The state was
  read from the point with the latest timestamp, but SQLite truncates
  `DateTime` to whole seconds, so the boundary pair bracketing a GPS outage
  routinely ties with the fix next to it — and the wrong point won. The state
  is now read from the last point, ties included.
- **Devices in a traditional-Chinese locale got simplified-Chinese map
  labels.** Only the bare `zh` prefix was mapped, to `zh-Hans`; `zh-TW`,
  `zh-HK` and `zh-MO` now request `zh-Hant` tiles.

### Removed
- The dead `accuracy_in_meters` preferences column (schema v12): always
  written as 0, threaded through the entity, model and data source, never read
  to drive anything. It was the residue of a user-facing GPS precision setting
  removed some versions ago as "confusing more than it helped" — which is
  precisely why sampling is now exposed as an intent instead of a number.

### Changed
- **The map is rendered by MapLibre Native** instead of
  `flutter_map` + `vector_map_tiles`. Protomaps remains the tile provider and
  the tile opt-out is unchanged. Zoom was the one interaction that janked
  consistently, because the old renderer rasterises per zoom level; measured on
  a Pixel 5 in profile, a zoom sweep went from 5 frames over budget to none.
  An idle map and the recording loop already dropped no frames in either stack,
  so this was not a fix for the app's central use case.

  The larger half of the case is structural: Protomaps' styles are now used
  verbatim. The old renderer cannot parse MapLibre `format` expressions and a
  real Protomaps style nests 91 of them in its label logic, so the app rewrote
  every `text-field`, replacing Protomaps' multi-script fallback with a flat
  coalesce. No third-party style document is parsed in Dart any more. Dropping
  the old renderer also lifts the `protobuf ^3` ceiling that made `pmtiles` 2.x
  unresolvable, which is a prerequisite for offline maps.

  Costs taken on knowingly: a ~13 MB opaque native library per ABI in a project
  whose premise is auditability; glyphs and sprites are fetched from
  `protomaps.github.io`, a host the old stack contacted for sprites only;
  the native SDK version must stay pinned because upstream declares a dynamic
  `13.0.+` range that does not exclude pre-releases; and R8/minify must stay
  off, upstream having had two release-only rendering bugs tied to it.
  Panning horizontally on the map no longer swipes between tabs — a platform
  view has to claim the gesture outright, or the bottom navigation takes it.
- **Toolchain** — Flutter 3.44.9; dependencies refreshed to their newest
  resolvable versions. `build_runner` / `drift_dev` / `dart_mappable_builder`
  are pinned behind their latest because every newer release requires
  `analyzer ^13`, which no Flutter stable ships yet — see the note in
  `pubspec.yaml`.
- **Architecture** — dependencies are now injected through constructors (with
  real defaults) instead of being constructed in place, and `get_it` is confined
  to the composition root. The four-layer bloc → use case → repository →
  datasource chain had no injection point anywhere, which is why most of the app
  was untestable; 11 pass-through use cases and 2 alias repositories were
  removed, and the `permissions` feature was flattened to match the structure
  every other feature uses.
- **Recording** — the recording state machine moved out of `MapBloc` into a
  dedicated `RecordingBloc`, and the GPS stream lifecycle into
  `PositionStreamController`. `MapBloc` is now map presentation only. Behaviour
  is unchanged; the map subtree no longer rebuilds on the 1 s elapsed tick by
  construction rather than by a `buildWhen` allowlist.
- **Time** — every wall-clock read goes through an injectable `Clock`, making the
  12 h abandoned-recording window, the 20 s stale-stream threshold and the
  pause/elapsed bookkeeping directly testable.
- **The map no longer waits for the first GPS fix.** It opens on a neutral
  world view and centres on the first valid fix; later fixes move the camera
  only while follow mode is on, so a user who panned keeps their view.

### Fixed
- **Preferences could silently fail to save.** The page dispatched Apply and
  popped in the same frame, so a failed write had no UI left to report to and was
  only logged — the user believed their settings were stored. The Apply button
  is gone entirely: every change is applied and persisted the moment the
  control moves, writes are serialised so rapid toggles land in order, and a
  failed write reports the failure and rolls the control back to the value
  that is actually stored.
- **The Preferences page overflowed** on a short viewport (and at large system
  font sizes), pushing the Apply button off screen and making the settings
  impossible to save. The page now scrolls.
- **The share card ignored the system font scale**, so a user with large
  accessibility text exported a visibly broken PNG they never saw before sharing.
  The card is pinned to `TextScaler.noScaling` and covered by golden tests.
- **`activity_points` → `activities` foreign key now cascades** (schema v9). It
  previously declared a reference with no `ON DELETE` action, so nothing at the
  SQLite level prevented orphan point rows; only the app's own transaction did.
- Indexed `activities.stopped_at`, used by the resume-after-kill lookup on every
  cold start.
- The GPX import size cap was lowered from 50 MB to 10 MB, which is what actually
  bounds peak memory (the file is read to a String and then copied to the parse
  isolate). The old comment justified it as billion-laughs/XXE mitigation; both
  claims were wrong and are now pinned by tests instead.
- Renaming an activity is now a single atomic write instead of a
  check-then-write, closing a (never observed) window where a concurrent
  delete could make the rename fail.
- The activities list orders start-time ties deterministically — two GPX
  imports of the same file share a start time to the second — so paged
  fetches can no longer skip or repeat a row across pages.
- **The lock-screen privacy toggle lied on Android API 24–26.**
  `setShowWhenLocked` exists only from API 27, and the manifest default kept
  showing the map on the lock screen whatever the preference said. The
  deprecated window flag now carries the setting on those versions.

### Removed
- **The dead OpenStreetMap public-traces stack** (~600 lines). Its only trigger
  had been commented out and its tables dropped in schema v8, but the code — and
  its call to `api.openstreetmap.org` carrying the user's map viewport — was
  still compiled in. For an app whose premise is "no network calls beyond what
  you can see in the source", that was the worst possible place to keep dead
  code.
- The dead `map_language` preferences column (schema v9) and the unused
  `KmMilestone.time` field, which was also the only non-UTC timestamp in the app.
- Six direct dependencies, with the old renderer: `flutter_map`,
  `flutter_map_location_marker`, `vector_map_tiles`, `vector_tile_renderer`,
  `executor_lib` and `latlong2`. Sixteen resolved packages left and thirteen
  arrived, so the dependency graph is barely smaller (185 → 182) — the saving is
  in the code the app no longer owns, not in its footprint.

### Accessibility
- `HoldToConfirmButton` — the only way to stop a recording — now exposes a button
  role, label, hint and tap/long-press actions, and announces its countdown. It
  was a bare `GestureDetector`, i.e. invisible to screen readers.
- Hardcoded font sizes across the UI now derive from the theme's text scale, so
  the app honours the system font size. Fixed sizes are retained only where the
  canvas itself is fixed (share card, map markers) and pinned explicitly.
- Contrast, tap-target size and label presence are now verified by tests using
  Flutter's accessibility guidelines. The palette already documented its WCAG
  ratios; nothing checked them.

### Internal
- Test suite grown from 118 to 312 (plus 79 for `furtive_share` and 13 for the
  viewer); line coverage of hand-written code from ~19% to ~57%, with a floor
  enforced in CI (`tool/coverage_threshold.py`).
- Stricter analysis: `strict-casts`, `strict-raw-types`, `avoid_dynamic_calls`,
  `cancel_subscriptions`, `close_sinks` and others. These immediately surfaced
  unchecked `dynamic` casts in the third-party Protomaps style parsing, where a
  schema change would have broken the map for every user at once.
- The database connection is wired to close if the service locator is ever
  reset; on mobile the OS reclaims the process first, but the composition
  root now owns the lifecycle it documents.

## [1.2.0] - 2026-07-15

Ships as 1.2.0+2 rather than 1.2.0+1: the Android versionCode had stayed at 1
across every prior release (1.0.0+1, 1.1.0+1, and this one was about to ship
as 1.2.0+1 too), which F-Droid and Android both require to strictly increase
between releases. 1.2.0 was never actually released before this, so the
build number is bumped in place rather than skipping ahead to a new version
name.

This release also includes a remediation pass following a full audit of
location tracking, permissions, GPS accuracy and privacy — see
`docs/AUDIT-2026-07.md` and `docs/REVIEW-2026-07-FULL-APP.md` for the detailed findings
and rationale behind the audit-related items below.

### Added
- **Internationalization** — app interface in 26 languages, map labels in 41,
  and locale-aware date formats. Override the language in Settings or the
  first-launch wizard.
- **First-launch wizard** — pick your defaults (map theme, language) and grant
  location permissions in a single flow.
- **GPX import** — import activities from other apps (Garmin, Strava, …); both
  track points and route points are supported.
- **Share an activity** as a card with map and stats through the system share
  sheet.
- **Activity stats** — per-kilometre splits chart with a pace ⇄ speed toggle,
  and D+ elevation gain (matching the Strava/Garmin convention).
- **Five map themes** — Light, Dark, White, Grayscale, Black.
- **Update check (opt-out)** — a once-a-day check against GitHub releases that
  you can turn off in Preferences; nothing is sent when it's disabled.
- **Reproducible builds** — anyone can rebuild from source and verify the
  published APK is byte-for-byte identical.
- **GPS outage detection ("signal lost")** — walking into a building or a
  tunnel (or the OS killing the app) stops GPS fixes without pausing the
  activity; previously the whole outage silently counted as active time
  (tanking the pace) and the map drew a solid straight line through the
  building. Detected outages are now recorded as a distinct "signal lost"
  span: elapsed time stays untouched, active duration/distance/pace exclude
  the gap, the map renders a discreet dashed line across the unknown
  stretch, the outage duration (with its straight-line distance) is shown in
  the activity detail, and GPX export/import represent the gap as separate
  track segments, as the GPX 1.1 spec prescribes for lost reception. The
  detection threshold adapts to the observed fix cadence (10× the rolling
  median interval between fixes, clamped to 30 s – 6 min) rather than using
  a fixed number or a speed cutoff — see `SignalGapDetector` for the design
  rationale and the OsmAnd/OpenTracks/academic prior art it draws on.
  Recordings made before this update are unaffected.
- **Notifications permission** — optionally grant it so the "Recording
  activity" notification is actually visible in the notification drawer on
  Android 13+ (it still works without it, just less visibly).
- **GPS fix quality is now used, not discarded** — recorded points carry
  horizontal/vertical accuracy when the platform reports it. Noisy or
  teleporting fixes (multipath, urban canyon) are filtered out of the live
  trace, and elevation gain (D+) is smoothed with a noise dead-band instead
  of summing every raw altitude wiggle — recordings made before this update
  are unaffected and keep their original numbers.
- **Map tiles preference** — turn off map tile loading in Preferences for a
  functional, tileless map with zero network requests, even on a build with
  a map key configured.
- **Lock-screen visibility preference** (Android) — turn off showing the
  live map/position on top of a locked screen while recording.
- Diagnostic logging of why the app's previous process disappeared (OS/OEM
  kill vs. you stopping it) to help make sense of "my recording just
  stopped" reports.

### Changed
- Activity recording: animated location marker with pulse and accuracy circle,
  kilometre markers on the map, hold-Stop-for-3-seconds to end (no accidental
  taps), and auto-redirect to the stats screen.
- Background recording keeps running with the screen off (wake-locked
  foreground service) and resumes your in-progress activity automatically if
  the system stops the app to save battery — reopening shows the live run
  instead of a blank map.
- The keyless / FOSS build now shows a functional map (your track on a blank
  canvas) instead of failing to load when no map key is configured.
- The activities list loads faster and uses less memory, and opening an
  activity loads its full track on demand.
- Permission requests are handled in-app where possible and only send you to
  system settings when that's actually required.
- **Package name changed to `com.ethicnology.furtive`** (was
  `com.example.furtive`). This is a one-way change made ahead of the app's
  first public F-Droid submission, while the installed base is still small
  — F-Droid rejects `com.example.*` application IDs, and an app ID cannot
  be changed after publication. If you already have an earlier build
  installed, export your activities to GPX before updating and re-import
  them after (the new package is a distinct app to Android; there is no
  in-place upgrade path across this change).
- Resuming an in-progress recording after the OS kills the app no longer
  depends on getting a fresh GPS fix first — a slow/cold GPS right after
  unlocking the phone could previously delay or skip the resume entirely,
  which is very likely what caused reports of an activity being
  unexpectedly "killed" after unlocking the screen.
- The one-shot "centre on me" GPS fix now times out instead of being able to
  hang indefinitely.
- `ACCESS_COARSE_LOCATION` is now requested alongside fine location, as
  Android 12+ expects — without it the precise-location permission dialog
  could silently fail to appear on some devices.
- GPX export now goes through the system share sheet instead of a folder
  picker — the folder picker never actually worked on iOS and failed for
  many folder choices on Android; sharing (Save to Files, another app, …)
  works reliably on both.
- The activities list now shows a retry button instead of a permanently
  spinning loader when it fails to load.
- Recording performance: the map no longer redraws its tiles, route line and
  kilometre markers every second — only the small stats overlay (timer,
  distance, pace) updates that often. On a long recording this noticeably
  reduces battery drain and jank.
- GPX import now parses the file off the main thread, so importing a large
  or long GPX no longer freezes the app briefly.

### Fixed
- Recorded points are timestamped at the moment of the GPS fix, keeping pace and
  distance correct even when the OS delivers a backlog after the app resumes.
- iOS no longer auto-pauses location updates, which could silently end an
  activity when you stood still.
- GPX import no longer counts the straight-line jump between separate track
  segments as travelled distance.
- Exported GPX files are written as UTF-8, so accented and non-Latin activity
  names are preserved.
- Shared route images keep their true shape regardless of latitude.
- Per-kilometre split times account for time spent stationary, and pace is
  formatted correctly.
- In-progress activities show live stats in the list instead of zeros.
- A rare timing issue could open the GPS position stream twice at once
  (e.g. right after finishing the setup wizard), duplicating recorded points
  and leaking a stream subscription.
- Per-kilometre splits: switching the chart to the km/h view could label the
  slowest kilometre as the fastest and vice versa.
- A failed "Start" tap could still flash the "Activity started" success
  banner on top of the error message.
- Preference changes (map theme, language, lock-screen visibility) could
  silently fail to apply immediately if you closed Settings right after
  tapping Apply, without any indication that anything went wrong.
- GPX export/import edge cases: coordinates extremely close to the
  equator/prime meridian could produce an invalid file (scientific
  notation); illegal control characters in an activity name (possible via a
  previously-imported GPX) could also invalidate the file; files using an
  XML namespace prefix, or a `<trk>` with track points not wrapped in a
  `<trkseg>`, could be rejected entirely instead of importing; a `<time>`
  value without a timezone is now correctly read as UTC (previously
  interpreted in the device's local timezone, shifting the recorded time
  depending on where the file was imported).
- "New version available" notifications from the opt-out GitHub update
  check now actually appear — they were being silently dropped on
  essentially every launch due to a navigation timing issue.
- An abandoned recording that gets auto-closed after being found stale no
  longer reports its "stopped at" time as the moment it was discovered,
  keeping its duration accurate.
- Preference changes (map theme, map tiles, lock-screen visibility) now
  actually apply immediately instead of silently requiring an app restart —
  the "apply live" logic was comparing a value against itself and always
  concluding nothing had changed.
- A single intermittent GPS fix with no altitude reading no longer inflates
  elevation gain by hundreds of metres; it's now correctly excluded from the
  smoothing instead of being treated as a trusted 0 m sample.
- A fast double-tap on "Start" could create two concurrent recordings, one
  of which silently sat in the activities list as a near-empty orphan.
- The background tracking watchdog no longer mistakes "every fix currently
  fails the accuracy filter" (normal under tree cover, indoors, in an urban
  canyon) for "the tracking service died", which used to restart a perfectly
  healthy foreground service and show a false "tracking gap" banner.
- The live location dot no longer freezes indefinitely if the OS suspends
  the position stream while nothing is being recorded — the watchdog now
  reopens it regardless.
- GPX import: track segments/tracks that are not in chronological order in
  the file (e.g. a GPX concatenated from several separate recordings) no
  longer have their straight-line gap silently counted as active
  distance/duration.
- A backlogged/out-of-order GPS fix (delivered by the OS after the fact) can
  no longer move the internal "last known good" anchor backwards, which
  previously spliced a small spurious zig-zag into the recorded distance.
- A database schema upgrade interrupted mid-way (app killed, battery pulled)
  no longer permanently corrupts the local database; the upgrade is now a
  single atomic transaction that cleanly retries on the next launch instead.
  Sideloading an older build over a newer database is now refused outright
  instead of silently corrupting the schema version.

### Security & privacy
- Added the legally required OpenStreetMap / Protomaps map attribution.
- The device name is no longer written to diagnostic logs.
- iOS: the local database and log file are now excluded from iCloud/iTunes
  backups, matching the opt-out Android already had.
- Old shared activity-card images are cleaned up instead of accumulating in
  the app's temporary storage indefinitely.
- Removed the (already unused) local storage of third-party OSM traces
  fetched while panning the map; any residual data from before this fix is
  purged from the database on upgrade.
- Removed the GitHub update check entirely. Obtainium and F-Droid already
  track releases, so the app no longer contacts `api.github.com` or needs an
  update-check preference/build flag.
- Hardened error logging around the (currently unused) public-traces search
  so a future re-enable can't leak a precise map viewport into the log file.
- Exported GPX files and shared activity-card images no longer risk deleting
  each other out from under an in-flight share; each now purges only its own
  file type, and any leftover from a previous session is also cleaned up at
  the next app launch instead of only at the next share/export.

[1.3.0]: https://github.com/ethicnology/furtive/releases/tag/1.3.0
[1.2.0]: https://github.com/ethicnology/furtive/releases/tag/1.2.0
