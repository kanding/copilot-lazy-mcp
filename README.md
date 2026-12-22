# copilot-lazy-mcp

Lazy MCP starts MCP servers and discovers their tools on demand. At startup, Copilot sees just two proxy tools: `search_mcp` and `call_tool`.
This keeps the context clean and leaves it up to the model to determine when it thinks an MCP server is needed for a task.

## How it works

Comparison between default Copilot MCP behavior and Lazy MCP.

![Native MCP starts all three servers in this example. Lazy MCP starts only Jira when Copilot searches for its tools.](./lazy_mcp_holistic_overview.png)

This was created with the use of AI.
