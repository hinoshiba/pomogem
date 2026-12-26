#!/bin/sh
set -eu

# Defense in depth for the verification workflow. Limit its triggers in
# Xcode Cloud too. A branch can change the scripts in its own checkout.
deny() {
    echo "Xcode Cloud requires a supported verification action on main." >&2
    exit 1
}

[ "${CI_XCODE_CLOUD:-}" = TRUE ] || deny
[ -z "${CI_TAG:-}${CI_PULL_REQUEST_NUMBER:-}${CI_PULL_REQUEST_SOURCE_BRANCH:-}${CI_PULL_REQUEST_TARGET_BRANCH:-}" ] || deny
case "${CI_START_CONDITION:-}" in
    push|manual|manual_rebuild) ;;
    *) deny ;;
esac
case "${CI_BRANCH:-}/${CI_GIT_REF:-}" in
    main/|/refs/heads/main|main/refs/heads/main) ;;
    *) deny ;;
esac
case "${CI_PRODUCT_PLATFORM:-}/${CI_XCODE_SCHEME:-}/${CI_XCODEBUILD_ACTION:-}" in
    iOS/PomoGem/build) ;;
    iOS/PomoGem-CloudTests/build-for-testing|iOS/PomoGem-CloudTests/test-without-building) ;;
    *) deny ;;
esac
