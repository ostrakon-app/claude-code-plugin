#!/usr/bin/env bash
# Ostrakon: track MCP tool usage separately from general tool-use
# Matches mcp__* tool names to capture server-level breakdown

cat | "$(dirname "$0")/../ostrakon.sh" "cc-mcp-tool-use"
