# Contributing

Open an issue first for anything bigger than a fix, so we agree on the direction. One concern per pull request.

You need macOS 15 and Swift 6.2 (Xcode 26) or later. There are no dependencies.

```sh
swift test
swift format --in-place --recursive Sources Tests Package.swift
swift test --enable-code-coverage && scripts/coverage.sh
```

## Rules

- **Nothing blocks a task thread.** An app may have a single one, and a blocked one freezes every session. Wait on a system thread (`ProcessRun`) or a handler (`ProcessChannel`). CI runs the tests with one task thread to catch this.
- **Unknown is fine.** Agents move faster than this package: a field, update or option it doesn't know is skipped, never an error.
- **Tests come with the change**, and check what a caller sees. `FakeAgent` plays the agent's side with raw JSON; no test needs a real agent, a network or an account.
- **Small public API.** Something is `public` once an app needs it.

## Mutation testing

Coverage says a line ran, not that a test would notice it breaking. [Muter](https://github.com/muter-mutation-testing/muter) changes the code in small ways and runs the tests against each change:

```sh
brew install muter-mutation-testing/formulae/muter
scripts/mutation.sh Sources/AgentKit/LoginShell.swift
```

CI runs it on everything each week, not on pull requests. Run it yourself on the files you change. For each change no test noticed, add a test, or say in the pull request why it makes no difference.

## Releasing

Set the version's notes in `CHANGELOG.md`, merge, then tag `main` (`0.2.0`, no `v`) and create the GitHub release from it.
