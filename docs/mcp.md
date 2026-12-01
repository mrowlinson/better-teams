# ostmac-mcp — Better Teams over MCP

`ostmac-mcp` is a stdio JSON-RPC (Model Context Protocol) server exposing
Better Teams chats to MCP clients such as Claude Desktop. It reuses
`OstMacCore` (same core, same session as the app) and has no GUI.

## Build

```sh
./scripts/build-rust.sh
cd swift && swift build -c release --product ostmac-mcp
# binary: swift/.build/release/ostmac-mcp
```

`ostmac-mcp --version` prints the version; `--help` prints usage.

`scripts/build-app.sh` bundles this binary into the app at
`Better Teams.app/Contents/MacOS/ostmac-mcp` — Settings ▸ Advanced ▸ MCP
shows "Installed" and that path when it's present.

## Claude Desktop config

Edit `~/Library/Application Support/Claude/claude_desktop_config.json`
(create it if missing), then restart Claude Desktop:

```json
{
  "mcpServers": {
    "better-teams": {
      "command": "/path/to/OstMac/swift/.build/release/ostmac-mcp"
    }
  }
}
```

Use the absolute path to your checkout's release binary. No arguments or
environment are needed.

## Tools

| Tool | Args | Effect |
|---|---|---|
| `list-chats` | `limit?` (1–100, default 20), `page_token?` | Recent chats (1:1 + group); `next_link` present when the core has more |
| `list-messages` | `chat_id`, `limit?` (default 50), `page_token?` | History for a chat or channel; `page_token` pages back |
| `send-message` | `chat_id`, `text`, `idempotency_key?` | Post one text message; reply carries the server message id; repeats with the same key replay the first answer |
| `react-message` | `chat_id`, `message_id`, `emoji` (👍❤️😂😮😢😠), `remove?` | Add/remove one emoji reaction |
| `list-teams` | — | Joined teams with channels |
| `list-channels` | `team_id?` | Channels (all, or one team); ids work in `list-messages` / `send-message` |
| `search-messages` | `query`, `limit?` (default 25), `from?` (default 0) | Search message text; sender, timestamp, preview per hit; `from`/`next_from` page windows |
| `list-activity` | `limit?` (default 20), `mentions_only?` | Activity feed; `mentions_only:true` keeps @-mentions |
| `list-agenda` | `limit?` (default 20) | Upcoming meetings with start, organizer, join link |
| `list-files` | `query?`, `chat_id?`, `limit?` (default 25), `include_download_url?` | `query` searches OneDrive, `chat_id` lists shared files, neither = recents; the preauthenticated `download_url` is omitted unless opted in |
| `get-presence` | `user_id?` | Own presence by default, or one other user's (a user id, not a chat id) |
| `catch-up` | `limit?` (default 10) | Sampled recent counts (not unread, not time-filtered) with newest sender/preview/time |

Tool results carry the payload as a JSON text block. Core failures
(unsigned, network) return `isError: true` with the message; malformed
requests get JSON-RPC errors (`-32700`/`-32600`/`-32601`/`-32602`).

## Sign-in boundary

Same rule as the app: device-code sign-in needs the owner in a browser.
Sign in once in the Better Teams app — the server reuses that on-disk
session (same user, same config dir). Until then every tool reports
unsigned and the assistant should say so instead of retrying.

## Protocol notes

- One JSON-RPC 2.0 message per line; responses on stdout, logs on stderr.
- Methods: `initialize` (negotiates `protocolVersion`: echoes yours
  when supported, else the server default; required before `tools/call`),
  `tools/list`, `tools/call`, `ping`. `notifications/*` without an id are
  never answered; with an id they are rejected. Batch (array) requests are
  rejected. Request ids must be strings or integers, never null.
- Manual probe:

```sh
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | swift/.build/release/ostmac-mcp
```

## Tests

`swift/Tests/OstMacMCPTests` drives the server through `MockTransport`
(lines in/out) and `MockTeamsClient` (canned chats/messages/teams, scripted
failures) — no network, no sign-in. Run via `./scripts/test.sh`.
