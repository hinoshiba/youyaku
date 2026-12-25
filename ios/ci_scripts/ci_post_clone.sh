#!/bin/sh
set -eu

# Validate the checkout before any dependency download.
cd "$(dirname "$0")"
./ci_pre_xcodebuild.sh
exec ../../Scripts/fetch-vendor.sh --ios
