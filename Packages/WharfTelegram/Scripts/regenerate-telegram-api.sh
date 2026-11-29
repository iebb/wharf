#!/bin/sh
# Regenerates Sources/TelegramAPI from the pinned schema. Run on a Mac.
# Adapted from Telisten's Scripts/regenerate-telegram-api.sh (BSD 3-Clause).
#
# To move to a new layer: download https://core.telegram.org/schema/json to
# Schema/telegram-api-layer<N>.json, delete the old file, review Telegram's
# layer changes, then update TelegramService.layer before running this.
set -eu

package_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
schema_file=$(ls "$package_dir"/Schema/telegram-api-layer*.json)
schema_layer=$(basename "$schema_file" | sed -n 's/telegram-api-layer\([0-9][0-9]*\)\.json/\1/p')
source_layer=$(sed -n 's/.*static let layer: Int32 = \([0-9][0-9]*\).*/\1/p' \
  "$package_dir/Sources/WharfTelegram/TelegramService.swift" | head -n 1)

if [ -z "$schema_layer" ] || [ "$schema_layer" != "${source_layer:-$schema_layer}" ]; then
  echo "Pinned schema is layer ${schema_layer:-unknown}; TelegramService expects ${source_layer:-unknown}." >&2
  exit 1
fi

temporary_dir=$(mktemp -d "${TMPDIR:-/tmp}/wharf-schema.XXXXXX")
trap 'rm -rf -- "$temporary_dir"' EXIT HUP INT TERM

git clone --quiet --depth 1 --branch 1.0.0 \
  https://github.com/UInt8Co/swift-mtproto.git "$temporary_dir/swift-mtproto"

output_dir="$package_dir/Sources/TelegramAPI"
rm -rf -- "$output_dir"
swift run --package-path "$temporary_dir/swift-mtproto" mtproto-gen-swift \
  --schema-url "$schema_file" \
  --output "$output_dir" \
  --mode client \
  --visibility public \
  --methods-file "$package_dir/Schema/telegram-methods.txt"
