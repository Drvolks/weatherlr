# CLAUDE.md - PréviCA

Bilingual (English/French) iOS 16+ / watchOS 10+ weather app fed by Environment Canada. Swift 6.2, strict concurrency.

- **PréviCA** (App Store) and **PréviCA+** (internal) are build configurations of the same targets, not separate targets:
  `Debug`/`Release` and `DebugInternal`/`ReleaseInternal`. Pick one with the scheme.
- Code only for PréviCA+ goes under `#if ENABLE_PWS` (personal weather stations) or `#if ENABLE_PRECIPITATION`.

## Build and test

Builds run locally on the Mac Studio's T3 instance, inside the Safehouse sandbox. Use `xcodebuild` directly.

Two gitignored files are required, and new worktrees lack them: `Configs/Secret.xcconfig` (bundle ID prefix, team, app group)
and `weatherlr/Secrets.plist` (`PWS_API_KEY`). Link the main checkout's. If one is missing there too, ask the user: never make
up values, print them or commit them.

```sh
main="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")"
for f in Configs/Secret.xcconfig weatherlr/Secrets.plist; do
  [ -e "$f" ] || { [ -f "$main/$f" ] && ln -s "$main/$f" "$f"; } || echo "missing: $f"
done

# iPhone app, with the watch app and widgets. "PréviCA" for the App Store variant
xcodebuild build -project weatherlr.xcodeproj -scheme "PréviCA+" \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .derivedData

# Without -only-testing, the PréviCA scheme also runs the UI tests
xcodebuild test -project weatherlr.xcodeproj -scheme "PréviCA" -only-testing:weatherlrTests \
  -destination 'platform=iOS Simulator,name=<from xcrun simctl list devices available>' -derivedDataPath .derivedData
```

- Build both schemes when a change touches `ENABLE_*` code.
- `couldn't create cache file … xcrun_db` is harmless.
- The project has no Swift packages, so it doesn't need the `-IDEPackageSupport…` options other projects use.
- Parser tests feed JSON straight to `JsonWeatherParser`; don't mock `URLSession`. UI tests launch the app with `-UITest`, which
  loads `ui_test_fixture.json` instead of using the network.

## Release (App Store Connect TestFlight)

PréviCA goes to Apple's TestFlight, not the home one. Run `./archive-all.sh` from the main checkout on `main`, with everything
committed and pushed. It pulls, archives, exports and uploads both apps, then pushes the tag `build-<N>`. The watch app is
embedded in the iOS archive. `--schemes "PréviCA+"` (or `"PréviCA"`) publishes only one.

- The `ASC_*` variables are already in the environment, and signing identities are in the agents' keychain. If a secret or a right
  is missing, don't work around the sandbox: stop and ask the user.
- N is the commit count, and App Store Connect refuses a number it already has. After a failure, rerun without committing, with
  `--schemes` for only the app that was not uploaded.
- The tag is pushed only when every upload of the run succeeded. If only its push failed, the builds are published:
  `git push origin refs/tags/build-<N>`, without rerunning.
- `security find-identity -v` wrongly says "0 valid identities" in the sandbox. To check signing, sign a file:
  `cp /bin/echo t && codesign -f --timestamp -s "Apple Distribution" t`.
- `Invalid Pre-Release Train` or `must contain a higher version`: that version is already approved. Raise every
  `MARKETING_VERSION` in `project.pbxproj`.

## Code

- The iOS app is UIKit with storyboards and plain MVC: don't migrate screens to SwiftUI along the way. The watch app and the
  widgets are SwiftUI.
- The `watch` target's code is in `watch Extension/`; `watch/` only holds its Info.plist, assets and entitlements.
- There is no shared framework: add each new file to `project.pbxproj`, in every target that needs it. For `WeatherFramework/`,
  that is usually `weatherlr`, `watch`, `weatherlr Widget` and `watch Widget`.
- Fix concurrency warnings instead of silencing them. No deprecated UIKit APIs, no unjustified force unwraps.

## Pitfalls

- `WeatherFramework/Rss/` is not dead code: `RssEntryToWeatherInformation.convertWeatherStatus()` maps the condition strings, in
  both languages, for the JSON parser too.
- `currentConditions.condition` can be missing (at night, or when a station is silent). `JsonWeatherParser` then uses the first
  hourly forecast; the day's summary is only a last resort, because it can mention rain expected later.
- `WeatherDay.tomorow` is misspelled on purpose: don't rename it.
- `WeatherViewController.decorate()` runs from `viewDidLayoutSubviews`, sometimes before outlets are connected: guard against nil.
  It rebuilds the toolbar to avoid empty Liquid Glass capsules on iOS 26.
