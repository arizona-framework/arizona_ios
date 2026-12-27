# Contributing to the Arizona iOS client

1. [Setup](#setup)
1. [Workflow](#workflow)
1. [License](#license)
1. [Reporting a bug](#reporting-a-bug)
1. [Requesting or implementing a feature](#requesting-or-implementing-a-feature)
1. [Submitting your changes](#submitting-your-changes)
   1. [Code Style](#code-style)
   1. [Committing your changes](#committing-your-changes)
   1. [Pull requests and branching](#pull-requests-and-branching)
   1. [Credits](#credits)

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

CI runs the tests, the wire check and the end-to-end tests.

## License

The Arizona iOS client is licensed under the [Apache License Version 2.0](LICENSE.md), for all code.

## Reporting a bug

No software is perfect, and this has bugs.

Bugs can be reported via
[GitHub issues: bug report](https://github.com/arizona-framework/arizona_ios/issues/new?template=bug_report.md).

Some contributors and maintainers may be unpaid developers working on the Arizona iOS client, in their own time,
with limited resources. We ask for respect and understanding, and will provide the same back.

If your contribution is an actual bug fix, we ask you to include tests that not only show the issue
is solved, but also help prevent future regressions related to it.

## Requesting or implementing a feature

Before requesting or implementing a new feature, do the following:

- search, in existing [issues](https://github.com/arizona-framework/arizona_ios/issues) (open or closed),
whether the feature might already be in the works, or has already been rejected,
- make sure you're using the latest code.

If this is done, open up a
[GitHub issues: feature request](https://github.com/arizona-framework/arizona_ios/issues/new?template=feature_request.md).

We may discuss details with you regarding the implementation, and its inclusion within the project.

We try to have as many of the Arizona iOS client's features tested as possible. Everything that a user can do,
and is repeatable in any way, should be tested.

## Submitting your changes

### Code Style

- indentation is 4 spaces, not tabs, with no trailing whitespace
- write small functions whenever possible, and use descriptive names for functions and variables
- comment tricky or non-obvious decisions made to explain their rationale

### Committing your changes

Pull requests are squash-merged into `main`.

Commit messages use a plain imperative subject line — no
`feat:`/`fix:`/`chore:` semantic prefixes. Subject only, no body
unless the change genuinely needs explanation (a one-line subject
beats a paragraph of preamble).

While it's OK (and expected) for your commit messages to relate the
*why* of a given change, be aware that the final commit (the merge
one) will be the PR title — so make it specific. This also helps
automated changelog generation.

### Pull requests and branching

Work on a branch of your fork, and open the pull request against `main`.

All fixes to the Arizona iOS client end up requiring a +1 from one or more of the project's maintainers.

During the review process, you may be asked to correct or edit a few things before it is
merged. Do send edits as individual commits to allow for gradual and partial reviews to be
done by reviewers.

### Credits

The Arizona iOS client has been improved by
[many contributors](https://github.com/arizona-framework/arizona_ios/graphs/contributors)!
