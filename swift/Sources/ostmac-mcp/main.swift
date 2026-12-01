// main.swift — om-mcp lane: ostmac-mcp stdio entry.
import Foundation
import OstMacCore
import OstMacMCP

private func usage() -> String {
    """
    ostmac-mcp \(AppIdentity.version) — Better Teams over MCP (stdio JSON-RPC).

    usage: ostmac-mcp [--version] [--help]

    Runs a Model Context Protocol server on stdin/stdout:
      initialize, tools/list, tools/call, ping.
    Tools: list-chats, list-messages, send-message, react-message, list-teams, list-channels,
      search-messages, list-activity, list-agenda, list-files, get-presence, catch-up.
    Sign in once in the Better Teams app; this server reuses that session.
    See docs/mcp.md for the Claude Desktop config.
    """
}

let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    print(usage())
    exit(0)
}
if args.contains("--version") || args.contains("-V") {
    print("ostmac-mcp \(AppIdentity.version)")
    exit(0)
}
guard RustCore.initialize() == 0 else {
    fputs("ostmac-mcp: core init failed\n", stderr)
    exit(1)
}
// The tools' account binding resolves here (MCPServer.initialize verifies
// the active profile per connection and rejects stale bindings); surface
// the starting profile for the operator log. Stdout stays JSON-RPC only.
let startingProfile = CoreLocal.activeProfileID()
if !startingProfile.isEmpty {
    fputs("ostmac-mcp: starting profile \(startingProfile)\n", stderr)
}
MCPServer().run(transport: StdioTransport(), client: LiveTeamsClient())
