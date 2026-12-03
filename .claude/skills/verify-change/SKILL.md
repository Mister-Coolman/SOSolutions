---
name: verify-change
description: Verify an iOS app change like a user would. Static checks everywhere; build, test and exercise the flow on a Mac; a manual checklist from the cloud. Use before saying a change is done.
---

# Verify a change

Evidence goes in `.verification/` (gitignored) and is summarized in the PR.

## 1. Static checks (anywhere, including cloud sessions)

```bash
python3 -I .claude/skills/verify-change/static-checks.py origin/<base-branch>
```

Checks plist/entitlements parse, `project.pbxproj` structure (braces, every referenced object
ID defined), Swift conflict markers and bracket balance, `git diff --check` (committed, staged and unstaged), and that no
`.DS_Store`, `xcuserdata` or real `Configs/*.xcconfig` is tracked. Writes
`.verification/static-checks.txt`. It **does not** compile Swift: a type error, a missing
import or a wrong API passes these checks.

## 2. Build and test (Mac with Xcode only)

These commands have not been confirmed from this repo yet. The first person to run them on a
Mac should fix them here and in `CLAUDE.md`.

```bash
(
  set -o pipefail  # without it, tee's success hides a failed build
  xcodebuild -project SOSolutions.xcodeproj -scheme SOSolutions \
    -destination 'platform=iOS Simulator,name=iPhone 17' build 2>&1 | tee .verification/build.log
)
```

- No shared scheme is committed; open the project in Xcode once so it auto-creates one.
- Needs `SOSolutions/Configs/Debug.xcconfig`, `Config.xcconfig` and `Secrets.xcconfig` (README
  "Set up the app"; templates in `ConfigExamples/`).
- `test` instead of `build` runs `SOSolutionsTests` (template only today).

## 3. Exercise the flow (Mac)

Run the affected screen and take a screenshot of each state you changed:

```bash
xcrun simctl io booted screenshot .verification/<what>-<state>.png
```

Calls, the camera and App Attest need a real device; the simulator can show layout and
non-call screens only. For call changes, run the server locally or use staging and place a
call to a test number.

## 4. From a cloud session (no Xcode)

You cannot build or run. In the PR:

- Say plainly: "Not compiled: written in a Linux cloud session."
- Paste the static-check summary.
- Give a **manual test checklist**: exact steps a person runs on a device, the expected
  result for each, and which ones cover the changed lines. Include the failure paths
  (server down, 4xx from the server, dispatcher hangs up first, user hangs up first).

## 5. Report

PR "Verification" section: commands run and results, screenshots or the checklist, and
anything not verified with the reason.
