#!/usr/bin/env bash
# Erzeugt Sources/MumbleProto/*.pb.swift aus Proto/*.proto.
# Voraussetzung: protoc im PATH. protoc-gen-swift wird aus der
# swift-protobuf-Abhängigkeit dieses Pakets gebaut.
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

echo "Erzeugt: $(ls Sources/MumbleProto/*.pb.swift | tr '\n' ' ')"
