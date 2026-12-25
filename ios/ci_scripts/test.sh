#!/bin/sh
set -eu
cd "$(dirname "$0")"

hook=./ci_pre_xcodebuild.sh
test -x "$hook"
test -s ../Youyaku.xcodeproj/xcshareddata/xcschemes/Youyaku.xcscheme

# Exercise the checked-in hook with a clean environment, without Apple accounts.
verify() {
    env -i PATH=/usr/bin:/bin CI_XCODE_CLOUD=TRUE CI_START_CONDITION=push \
        CI_BRANCH=main CI_GIT_REF=refs/heads/main \
        CI_PRODUCT_PLATFORM=iOS CI_XCODE_SCHEME=Youyaku \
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
reject CI_XCODEBUILD_ACTION=build-for-testing
reject CI_XCODEBUILD_ACTION=test-without-building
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
# Keep the real network and vendor directory out of policy tests.
test -x ./ci_post_clone.sh
test -x ../../Scripts/fetch-vendor.sh
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/ios/ci_scripts" "$fixture/Scripts"
cp ci_pre_xcodebuild.sh ci_post_clone.sh "$fixture/ios/ci_scripts/"
cat > "$fixture/Scripts/fetch-vendor.sh" <<'MOCK'
#!/bin/sh
set -eu
touch ../../invoked
test "$#" = 1 && test "$1" = --ios || exit 1
MOCK
chmod +x "$fixture/Scripts/fetch-vendor.sh"
hook="$fixture/ios/ci_scripts/ci_post_clone.sh"
reject CI_XCODEBUILD_ACTION=archive
reject CI_START_CONDITION=pr_open
reject CI_TAG=release
test ! -f "$fixture/invoked"
verify
test -f "$fixture/invoked"

echo "Xcode Cloud policy checks passed."
