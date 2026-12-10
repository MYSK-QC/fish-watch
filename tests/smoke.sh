#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc Sources/Shared/Models.swift Sources/Shared/Conversation.swift Sources/Shared/ChatClient.swift Sources/Shared/PushRegistrationPolicy.swift \
    tests/ChatFlowSmoke.swift -o "$tmp/fishwatch-smoke"
"$tmp/fishwatch-smoke"
