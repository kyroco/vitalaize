#!/bin/bash
# Installs the released landfall in a cloud session when it is missing, so a
# Masthead worker can hand its work in through Landfall with nothing typed.
set -euo pipefail

# Only cloud sessions: on a Mac or Linux machine of your own, install Landfall once by hand.
if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

# Already installed: download nothing.
if command -v landfall >/dev/null 2>&1; then
  exit 0
fi

# The install line from Landfall's README; its output goes to stderr so it never reads as hook output.
curl -fsSL https://github.com/kyroco/landfall/releases/latest/download/install.sh | sh >&2
