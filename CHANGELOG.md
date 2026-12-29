# Changelog

Versions follow [Semantic Versioning](https://semver.org). Before 1.0, a minor version may change the API.

## 0.3.0

- `AcpSession`: with `Settings.subagents` on, subagents keep working when you interrupt the agent, with agents that expose them. What they say and do stays out of the agent's turns.
- `subagentsAtWork` tells whether any is at work, and `subagentApprovals` what they wait for your OK on. Turn the setting on only if your app answers those: a subagent waits until it does.
- `ApprovalRequest.id` is now unique to each request, no longer the agent's own id, so an answer always reaches the request it's for.

## 0.2.0

- `AcpSession`: a message sent right after an interruption waits until the agent has stopped, so it's no longer refused and lost. Messages that wait are sent together. `stopLimit` says how long to wait for an agent that never confirms.
- `AcpSession`: MCP servers are offered only to an agent that announces MCP over HTTP. `canUseServers` tells which case it is, and `preambleWithoutServers` is what the others are told instead.

## 0.1.0

First release.

- `AgentSession`: one protocol for a live conversation with an agent, with its replies, tool activity and approvals.
- `AcpSession`: an agent over the Agent Client Protocol, started as a child process, with model and option switching, MCP servers, and picking up an earlier session.
- `AgentPreset`: tested commands for Claude, Codex, Copilot, opencode, omp and Hermes.
- `MCPRegistration`: adds an app's local MCP server to omp and Claude Code.
- `LoginShell`, `ProcessRun` and `AgentLog`: what an app opened from Finder needs to run command line agents.
