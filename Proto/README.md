# Protocol definitions

`Mumble.proto` and `MumbleUDP.proto` are taken unchanged from
<https://github.com/mumble-voip/mumble> (`src/`, branch `master`,
commit `0d30a6da86c4b2ffd42db13bba62abbed0618ff6`).

Copyright (C) The Mumble Developers, BSD 3-Clause; license text in
`LICENSE.mumble`.

The Swift code generated from them is checked in under
`Sources/MumbleProto/`. Regenerate it with `Scripts/generate-proto.sh`
(requires `protoc`).
