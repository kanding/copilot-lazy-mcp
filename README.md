# copilot-lazy-mcp

Lazy MCP starts local stdio servers or connects to Streamable HTTP endpoints and discovers their tools on demand. At startup, Copilot sees just two proxy tools: `search_mcp` and `call_tool`.
This keeps the context clean and leaves it up to the model to determine when it thinks an MCP server is needed for a task.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="./lazy_mcp_holistic_overview.png">
  <img src="./lazy_mcp_holistic_overview_dark.png" alt="Native MCP starts all three servers in this example. Lazy MCP starts only Jira when Copilot searches for its tools.">
</picture>
