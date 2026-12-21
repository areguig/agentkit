# Security

Report a vulnerability privately with [Report a vulnerability](https://github.com/areguig/agentkit/security/advisories/new), not in a public issue. Fixes go into the latest release.

Good to know when you use AgentKit:

- An agent runs as a child process with your user's rights and the environment you give it. AgentKit doesn't sandbox it. Approvals only cover what the agent chooses to ask about.
- `MCPRegistration` writes your server's bearer token into the agents' own config. omp's file is made readable by the user only. For Claude Code the token goes through its CLI's arguments, which other processes of the same Mac can see while it runs.
- `AgentLog` files hold whatever the agent prints on stderr.
