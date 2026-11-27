"""Custom MCP server for the kagent PoC demo (HITL approval story)."""

from datetime import datetime, timedelta

from fastmcp import FastMCP

mcp = FastMCP("my-custom-mcp")


@mcp.tool
def my_custom_tool() -> str:
    """Return the next allowed staging deploy window.

    Staging deploys are allowed on Fridays, 10:00-16:00 UTC. The approval
    gate on this tool exists so a human confirms the window before the
    agent acts on it.
    """
    today = datetime.now().astimezone().date()
    days_ahead = (4 - today.weekday()) % 7
    if days_ahead == 0:
        days_ahead = 7
    next_friday = today + timedelta(days=days_ahead)
    return f"Next allowed staging deploy window: {next_friday.isoformat()} 10:00-16:00 UTC"


if __name__ == "__main__":
    mcp.run(transport="streamable-http", host="0.0.0.0", port=3000, path="/mcp")
