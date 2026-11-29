#!/bin/bash
set +x
set -euo pipefail
[[ ${CI_XCODEBUILD_ACTION:-} == archive ]] || exit 0
source "$(dirname "$0")/wharf-cloud.sh"
if [[ $telegram_count != 0 ]]; then check_identity_file; fi
