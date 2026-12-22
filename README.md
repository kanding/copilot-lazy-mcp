# copilot-lazy-mcp

Lazy MCP starts MCP servers and discovers their tools on demand. At startup, Copilot sees just two proxy tools: `search_mcp` and `call_tool`.
This keeps the context clean and leaves it up to the model to determine when it thinks an MCP server is needed for a task.

### Comparison with Default Copilot MCP behavior

<picture>
  <source media="(prefers-color-scheme: light)" srcset="./lazy_mcp_holistic_overview.png">
  <img src="./lazy_mcp_holistic_overview_dark.png" alt="Native MCP starts all three servers in this example. Lazy MCP starts only Jira when Copilot searches for its tools.">
</picture>

In this example, which servers Copilot starts and which tools it exposes depend on its configuration and Tool Search support. By default, Lazy MCP shuts down servers after five minutes of inactivity.

This was created with the use of AI.
