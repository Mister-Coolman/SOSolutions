# Claude Code cloud environment

Cloud sessions for this repo run on a Linux VM: **no Swift toolchain, Xcode or simulator**.
They can edit code and docs, run the static checks
(`.claude/skills/verify-change/static-checks.py`, Python 3 standard library only) and
review. Building, testing and running the app happen on a Mac.

## Setup script

Nothing to install for this repo. Use the shared script in the server repo's
`docs/cloud-environment.md` (`Mister-Coolman/SOSolutions-Server`): it sets up Node 24 and the
server's dependencies and skips anything for a repo that isn't checked out, so the same
environment works for sessions with either or both repos.

## Secrets

None are needed: the app's `SERVER_BASE_URL` and `APP_API_KEY` live in the gitignored
`SOSolutions/Configs/*.xcconfig`, which cloud sessions don't use. If a task ever needs an API
key, add it as a **network secret** for that host in the environment settings. Never put keys
in environment variables, the setup script, committed files or chat.

## SessionStart hook

`.claude/settings.json` runs `scripts/install_pkgs.sh` at session start. Outside cloud
sessions (`CLAUDE_CODE_REMOTE` unset) it does nothing; in the cloud it prints what the VM can
and can't do.
