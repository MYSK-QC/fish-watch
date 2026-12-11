#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc Sources/Shared/Models.swift Sources/Shared/Conversation.swift Sources/Shared/ChatClient.swift Sources/Shared/PushRegistrationPolicy.swift Sources/Shared/PushNavigationPolicy.swift \
    Sources/Shared/PersonalGateway.swift tests/PersonalOnboardingSmoke.swift tests/ChatFlowSmoke.swift -o "$tmp/fishwatch-smoke"
"$tmp/fishwatch-smoke"

if [[ "$(uname -s)" == Darwin ]]; then
    swiftc Sources/Shared/Models.swift Sources/Shared/FishImageCodec.swift \
        tests/ImageDecodeSmoke.swift -o "$tmp/fishwatch-image-smoke"
    "$tmp/fishwatch-image-smoke"
fi
