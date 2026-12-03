#!/bin/bash
# SessionStart hook (see .claude/settings.json). Cloud sessions only.
# There is nothing to install for the iOS app on Linux: Swift packages resolve in Xcode.
# This only reminds the agent what the VM can and can't do.
set -euo pipefail
[ "${CLAUDE_CODE_REMOTE:-}" = "true" ] || exit 0

echo "SOSolutions (iOS) cloud session: Linux VM, no Swift/Xcode. You can edit, run"
echo "  python3 -I .claude/skills/verify-change/static-checks.py"
echo "and review, but cannot build or run the app. Say 'not compiled' in the PR."
command -v python3 >/dev/null || echo "WARNING: python3 not found; static checks unavailable."
