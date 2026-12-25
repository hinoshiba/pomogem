#!/bin/sh
set -eu
cd "$(dirname "$0")"

hook=./ci_pre_xcodebuild.sh
test -x "$hook"
test -s ../PomoGem.xcodeproj/xcshareddata/xcschemes/PomoGem.xcscheme

# Exercise the checked-in hook with a clean environment, without Apple accounts.
verify() {
    env -i PATH=/usr/bin:/bin CI_XCODE_CLOUD=TRUE CI_START_CONDITION=push \
        CI_BRANCH=main CI_GIT_REF=refs/heads/main \
        CI_PRODUCT_PLATFORM=iOS CI_XCODE_SCHEME=PomoGem \
        CI_XCODEBUILD_ACTION=build "$@" "$hook"
}
reject() {
    if verify "$@" >/dev/null 2>&1; then
        echo "Unexpected Xcode Cloud action allowed" >&2
        exit 1
    fi
}

verify
verify CI_START_CONDITION=manual CI_GIT_REF=
verify CI_START_CONDITION=manual_rebuild CI_BRANCH=
verify CI_XCODEBUILD_ACTION=build-for-testing
verify CI_XCODEBUILD_ACTION=test-without-building
reject CI_XCODE_CLOUD=
reject CI_START_CONDITION=pr_update
reject CI_START_CONDITION=pr_open CI_BRANCH=main
reject CI_START_CONDITION=schedule
reject CI_START_CONDITION=
reject CI_BRANCH=feature
reject CI_GIT_REF=refs/tags/main
reject CI_BRANCH= CI_GIT_REF=
reject CI_TAG=main
reject CI_PULL_REQUEST_NUMBER=1
reject CI_XCODE_SCHEME=Unknown
reject CI_PRODUCT_PLATFORM=Other
reject CI_XCODEBUILD_ACTION=
reject CI_XCODEBUILD_ACTION=archive
reject CI_XCODEBUILD_ACTION=analyze

echo "Xcode Cloud policy checks passed."
