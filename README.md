# Arizona iOS client

The **iOS client** for [Arizona](https://github.com/arizona-framework/arizona)'s
`?json` render target -- the native counterpart of the browser client in
arizona's `assets/js/` and of the [Android client](https://github.com/arizona-framework/arizona_android).
The server holds all state and logic and ships a cached-statics + diff stream over a
WebSocket; this thin client rebuilds a **SwiftUI** view tree from it and relays events
back. No app logic runs on the device.

The wire protocol is defined by arizona's `include/arizona_wire.hrl` and
`include/arizona_effect.hrl`; `make check-wire` compares this client's codes against
them. The client contract is in arizona's
[`docs/json.md`](https://github.com/arizona-framework/arizona/blob/main/docs/json.md).

It is built and tested against the arizona ref pinned in `.arizona-version`: an arizona
release tag, or `main` between releases. A tag means an arizona change never breaks it
on its own: moving to a newer arizona is a PR here that bumps the pin, and CI checks it.
While the pin is a release tag, Renovate opens that PR for each arizona release. While
it is `main`, the pin follows arizona as it lands, and is set by hand to the next
release tag when arizona releases.

## Layout

- **`AzWire`** -- the protocol logic: op codes (`Wire.swift`), the node tree, the
  WebSocket client and its transport. Pure Swift, tested on any platform.
- **`AzClientUI`** -- the vocabulary-agnostic SwiftUI renderer.
- **`Sample/`** -- an XcodeGen app spec plus XCUITest e2e that open `/json/menu` and
  drive each example.

## Verify

```bash
make test        # swift test (any platform; Docker: swift:6.1)
make arizona     # clone the pinned arizona into _arizona, once per pin
make check-wire  # needs it compiled (`make server` does that)
```

The sample app and the Simulator e2e need macOS + Xcode + `brew install xcodegen`.
Start arizona's e2e server, then run the tests (the Simulator reaches the host's
`localhost:4040` directly):

```bash
make server      # in another terminal
make e2e
```

CI lives in `.github/workflows/ci.yml`. `ARIZONA_DIR=../arizona` points the targets at
another arizona checkout.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[Apache License 2.0](LICENSE.md).
