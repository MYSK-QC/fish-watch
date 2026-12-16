#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
if [[ "${1:-}" == "--dsh-lab" ]]; then
    set -- -D FISHWATCH_DSH_LAB
elif [[ "$#" -ne 0 ]]; then
    echo 'usage: bash tests/smoke.sh [--dsh-lab]' >&2
    exit 2
fi
swiftc "$@" Sources/Shared/Models.swift Sources/Shared/Conversation.swift Sources/Shared/ChatClient.swift Sources/Shared/PushRegistrationPolicy.swift Sources/Shared/PushNavigationPolicy.swift \
    Sources/Shared/OutgoingPhoto.swift Sources/Shared/GatewayTransition.swift Sources/iOS/PhotoOutbox.swift \
    tests/GatewayTransitionSmoke.swift tests/PhotoSendSmoke.swift tests/ChatFlowSmoke.swift -o "$tmp/fishwatch-smoke"
"$tmp/fishwatch-smoke"

if [[ "$(uname -s)" == Darwin ]]; then
    swiftc Sources/Shared/Models.swift Sources/Shared/FishImageCodec.swift \
        tests/ImageDecodeSmoke.swift -o "$tmp/fishwatch-image-smoke"
    "$tmp/fishwatch-image-smoke"
    swiftc Sources/Shared/Models.swift Sources/Shared/Conversation.swift Sources/Shared/ChatClient.swift \
        Sources/Shared/OutgoingPhoto.swift Sources/Shared/GatewayTransition.swift Sources/iOS/PhotoPreparation.swift tests/PhotoPreparationSmoke.swift \
        -o "$tmp/fishwatch-photo-preparation"
    "$tmp/fishwatch-photo-preparation"
fi
