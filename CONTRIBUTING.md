# Contributing to the Arizona iOS client

How to report a bug, request a feature and submit your changes is in the
[contributing guide of arizona-framework](https://github.com/arizona-framework/.github/blob/main/CONTRIBUTING.md).
This page has what is special here.

## Setup

You need Swift; CI tests with 6.1. The sample app and the Simulator tests need
macOS, Xcode and `brew install xcodegen`.

```bash
git clone https://github.com/arizona-framework/arizona_ios.git
cd arizona_ios
make test
```

## Workflow

The end-to-end tests run against Arizona's own test server, from the Arizona
version pinned in `.arizona-version`. It needs the Erlang/OTP, rebar3 and
Node.js versions in Arizona's `.tool-versions`. `make arizona` clones it into
`_arizona`; delete that folder first to get a newer one. `ARIZONA_DIR=../arizona`
uses another checkout.

- **`make test`** -- the protocol logic, on any platform.
- **`make server`** -- starts the test server, in another terminal.
- **`make check-wire`** -- compares this client's codes with Arizona's
  headers. Needs `_arizona` compiled, which `make server` does.
- **`make build`** -- builds the sample app.
- **`make e2e`** -- drives the examples on the iOS Simulator, against the
  running server. It uses an iPhone 16; for another one, pass
  `DESTINATION='platform=iOS Simulator,name=...'`.

CI runs the tests, and for pull requests that change more than texts the wire
check and the end-to-end tests. Those need a Mac, which GitHub does not always have:
a `simulator-e2e` that ends as cancelled is repeated by itself.
