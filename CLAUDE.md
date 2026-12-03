# SOSolutions (iOS)

SwiftUI iOS app that lets deaf and hard-of-hearing users hold a live 911 call by text. The
backend lives in `Mister-Coolman/SOSolutions-Server` (Node.js); most call logic is shared
between the two, so read both sides for anything that touches a call.

**Read `docs/ARCHITECTURE.md` first; update it when a PR changes structure** (new screen or
file, new server route or WebSocket message, new package, new build setting).

## Commands

| What | Where | Command |
| --- | --- | --- |
| Static checks | anywhere (cloud OK) | `python3 -I .claude/skills/verify-change/static-checks.py` |
| Build | Mac with Xcode only | `xcodebuild -project SOSolutions.xcodeproj -scheme SOSolutions -destination 'platform=iOS Simulator,name=<device>,OS=<version>' build` (confirmed by the Mac visual-review session with `name=iPhone 17e,OS=27.2`) |
| Unit tests | Mac with Xcode only | same with `test`; `SOSolutionsTests` is the Xcode template, no real tests yet |
| UI tests | Mac with Xcode only | `build-for-testing`, then `test-without-building -parallel-testing-enabled NO` (same project, scheme and destination) |
| Run | Mac with Xcode only | open `SOSolutions.xcodeproj`, run on a device (calls, camera and App Attest need real hardware) |

Notes:

- **Cloud sessions run on Linux: no Swift toolchain, no Xcode, no simulator.** They can edit
  code, run the static checks and review, but cannot compile or run the app. Say so in every
  PR from a cloud session; never claim a build or test passed unless it actually ran.
- **No shared scheme is committed** (`SOSolutions.xcodeproj/xcshareddata/xcschemes/` doesn't
  exist). `xcodebuild -scheme SOSolutions` works only on a Mac where Xcode has auto-created the
  scheme (open the project in Xcode once).
- Give the destination an `OS=`: with two simulator runtimes installed the device names repeat
  and `xcodebuild` won't pick one. List them with `xcrun simctl list devices available`.
- Building needs the gitignored `SOSolutions/Configs/*.xcconfig` (see README "Set up the app").
- Signing uses a **free personal team**: no App Attest in Debug, no TestFlight/App Store. Don't
  commit local team or bundle-ID changes to `project.pbxproj`.

## Work loop

1. **Ask before you build.** Answer from the code: which views/managers are involved (see
   `docs/ARCHITECTURE.md`), which existing code to copy, whether the server contract changes.
2. **Plan with a checkpoint.** Use the `plan-task` skill. For size M or larger, or an area
   you haven't read yet, stop and wait for approval before editing.
3. **Size the task.** More than about 3 hours of human work → propose a split before coding.
4. **Build to an existing pattern.** Name the file/function you're imitating.
5. **Verify like a user.** Use the `verify-change` skill: static checks everywhere; on a Mac,
   build, test and run the affected flow in the simulator or on a device with screenshots.
   From the cloud, write the exact manual checks the user must run.
6. **Self-review.** Run the `reviewer` subagent on the diff and plan. Fix findings and run it
   again until there are no high or medium findings.
7. **Capture knowledge.** Record corrections and discovered facts here, in
   `docs/ARCHITECTURE.md` ("Sharp edges"), or in a skill.
8. **Retrospective.** Use the `retro` skill; the PR description ends with it.

**Definition of done:** static checks pass; on a Mac the app builds and the affected flow was
exercised (screenshots in `.verification/`), or, from the cloud, a manual test checklist is in
the PR and the PR says it wasn't compiled; reviewer subagent has no high/medium findings;
CLAUDE.md / ARCHITECTURE.md / skills updated if anything was learned; server-side changes
listed if the contract changed.

**Sizing rule:** more than about 3 hours of human work → propose a split before coding.

**Knowledge rule:** when the user corrects you, propose the matching edit to this file,
`docs/ARCHITECTURE.md`, or a skill in the same PR.

## Parallel work

- Use Explore-type subagents for wide searches; use the `reviewer` subagent for review.
- When a task splits into independent parts, list them (goal, files, branch name each) so
  the user can launch one cloud session per part, each on its own branch.
- Contract changes span both repos: list the app part and server part separately. The
  server deploys first and must keep the current App Store build working.
- Stacked PRs (one based on another's branch): merge the bottom one, then check that the
  next one's base has switched to `main` before merging it. Merged too soon, it lands in the
  old base branch instead (this happened to #13). Prefer basing each PR on `main` when the
  changes don't overlap.

## Repo conventions

- Commits and PRs appear as the human author only: no AI co-author trailers or
  "Generated with" footers.
- Don't push to `main`; work on a branch and let the user open or merge the PR.
- Never commit `SOSolutions/Configs/` (real server URL and app key), `.DS_Store` or
  `xcuserdata/`.
