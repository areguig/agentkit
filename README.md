# AgentKit

[![CI](https://github.com/areguig/agentkit/actions/workflows/ci.yml/badge.svg)](https://github.com/areguig/agentkit/actions/workflows/ci.yml)
[![Mutation testing](https://github.com/areguig/agentkit/actions/workflows/mutation.yml/badge.svg)](https://github.com/areguig/agentkit/actions/workflows/mutation.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Talk to coding agents from a Mac app: Claude, Codex, Copilot, opencode, omp, Hermes, or any other that speaks the [Agent Client Protocol](https://agentclientprotocol.com) (ACP).

AgentKit starts the agent installed on the Mac, streams its replies and tool activity, passes on its permission requests, and switches its model. It has no dependencies. It was taken out of [Lair](https://github.com/areguig/lair), which uses it for its voice calls with agents. It has nothing to do with OpenAI's product of the same name.

## Install

macOS 15 or later, Swift 6.2 or later. In `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/areguig/agentkit.git", .upToNextMinor(from: "0.2.0")),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "AgentKit", package: "agentkit"),
        .product(name: "AgentKitACP", package: "agentkit"),
    ]),
]
```

An app that uses the App Sandbox can't start the user's agents.

## Use

```swift
import AgentKit
import AgentKitACP

let folder = URL(filePath: "/path/to/project")
let agent = AgentPreset.claude
let channel = try ProcessChannel(
    command: agent.command, directory: folder, environment: await LoginShell.environment(),
    errorLog: AgentLog.url(for: agent.id))
let session = AcpSession(
    channel: channel, settings: .init(directory: folder.path, preamble: nil, ownTurnQuiet: .seconds(2)))

for try await reply in try session.ask("What does this project do?") {
    switch reply {
    case .text(let text): print(text, terminator: "")
    case .approval(let request): try session.answer(request, decision: .deny)  // ask your user
    case .activity(.toolStarted(_, let name, _)): print("[\(name)]")
    case .activity: break
    }
}
session.stop()
```

A session also tells, as streams: `models` and `options` it offers, `details` of what it runs, `problems` between turns, and `ownTurns`, the ones the agent takes by itself when its background work ends.

With `subagents` on in the settings, an agent's subagents go on when you interrupt it. `subagentsAtWork` tells whether any is at work, and `subagentApprovals` lists what they wait for your OK on: `answer` each one, or that subagent waits forever.

## What's inside

| Product | Type | What it does |
|---|---|---|
| `AgentKit` | `AgentSession` | The protocol your app talks to, whatever runs the agent |
| | `AgentPreset` | The command that starts each known agent, and whether it's installed |
| | `MCPRegistration` | Adds your app's local MCP server to omp and Claude Code |
| | `LoginShell` | The terminal's `PATH`, which an app opened from Finder doesn't get |
| | `ProcessRun` | Runs a short command without blocking a task thread |
| | `AgentLog` | One log per agent, in `~/Library/Logs/<app>/` |
| `AgentKitACP` | `AcpSession` | An `AgentSession` over ACP: approvals, model and options, MCP servers, picking up an earlier session |
| | `ProcessChannel` | The agent's process, one JSON message per line; `LineChannel` to bring your own |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Every change runs the tests on two Xcode versions, and mutation testing runs on the whole package each week.

## License

[MIT](LICENSE)
