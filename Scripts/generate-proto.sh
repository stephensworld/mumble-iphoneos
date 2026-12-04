#!/usr/bin/env bash
# Generates Sources/MumbleProto/*.pb.swift from Proto/*.proto.
# Requirement: protoc in PATH. protoc-gen-swift is built from this
# package's swift-protobuf dependency.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product protoc-gen-swift >/dev/null
PLUGIN="$(swift build -c release --show-bin-path)/protoc-gen-swift"

protoc \
  --plugin=protoc-gen-swift="$PLUGIN" \
  --swift_opt=Visibility=Public \
  --swift_out=Sources/MumbleProto \
  --proto_path=Proto \
  Proto/Mumble.proto Proto/MumbleUDP.proto

echo "Generated: $(ls Sources/MumbleProto/*.pb.swift | tr '\n' ' ')"
