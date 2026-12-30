# tg-log-bot (Julia)

Julia Telegram bot that logs every incoming message into SQLite, downloads
photos, and can optionally act as an AI group member backed by a local
OpenAI-compatible LLM (for example llama.cpp `llama-server`).

The project is organized as explicit submodules under `src/`:

| Module | File | Responsibility |
| --- | --- | --- |
| `Utils` | `src/utils.jl` | Small JSON/text helpers |
| `Config` | `src/config.jl` | `config.ini` parsing and validation |
| `Database` | `src/database.jl` | SQLite messages and notes storage |
| `Telegram` | `src/telegram.jl` | Telegram Bot API client |
| `Sessions` | `src/session_manager.jl` | JSONL session tree, state snapshots, and compaction |
| `LLM` | `src/llm.jl` | PromptingTools client wrapper for the local LLM |
| `Agent` | `src/agent.jl` | Agent state, tools, tool-call loop, and vision attachment |
| `Bot` | `src/bot.jl` | Polling loop, logging, and per-chat agent workers |

`src/TgLogBot.jl` only wires these modules together and exports the public API.

## Requirements

- Julia 1.10+ (tested with 1.13)
- Packages declared in `Project.toml` / `Manifest.toml`:
  `HTTP`, `JSON3`, `SQLite`, `DBInterface`, `PromptingTools`, `UUIDs`, `Dates`.
  To reinstall them from scratch:

  ```sh
  julia --project=. -e 'using Pkg; Pkg.instantiate()'
  ```

## Configuration

All settings live in `config.ini`. Copy `config.ini.example` to `config.ini`
and edit it:

```ini
[Bot]
Token = YOURTOKEN
Admin = username
AdminId = 123456789
Database = log.db
ApiBase = https://api.telegram.org
DownloadPhotos = true
PhotoDir = photos
PollTimeout = 30

[Agent]
Enabled = true
# Comma-separated chat ids to monitor. Empty means all groups/supergroups.
ChatIds =
SystemPrompt = You are a long-lived member of this Telegram group chat...
MaxSteps = 8
DefaultSleepMinutes = 15
MaxBatchMessages = 20
MaxImagesPerTurn = 4
SessionsDir = sessions

[LLM]
BaseUrl = http://127.0.0.1:8080/v1
Model = local-model
ApiKey = not-needed
Timeout = 120
ContextWindow = 8192
ReserveTokens = 2048
KeepRecentTokens = 1800
Temperature = 0.7
MaxTokens = 1024
```

- `AdminId` (preferred) or `Admin` (`@username` / username / numeric chat id)
  receives database/agent error notifications.
- `[Agent] Enabled = false` keeps the bot in logging-only mode.
- `ChatIds` restricts the agent to specific chats; when empty, all
  groups/supergroups are monitored. Messages are always logged regardless.
- `MaxImagesPerTurn` limits how many downloaded photos are attached to one
  agent turn; set it to `0` to disable vision attachments.
- `SessionsDir` stores one append-only JSONL session per chat.
- `ContextWindow`, `ReserveTokens`, and `KeepRecentTokens` control automatic
  session compaction (`ReserveTokens + KeepRecentTokens` must be smaller than
  `ContextWindow`).
- `SystemPrompt` can be a long line or use indented continuation lines.

## Running

Start a local llama.cpp server with tool calling and, for vision, a multimodal
model/projector:

```sh
llama-server -m model.gguf --mmproj mmproj.gguf --jinja --port 8080
```

Then run the bot:

```sh
julia --project=. tg-log-bot.jl           # uses ./config.ini
julia --project=. tg-log-bot.jl other.ini # or a custom config path
```

Or run the executable script from the repository root:

```sh
./tg-log-bot.jl
```

## Database

The SQLite `messages` schema is identical to the original Haskell version, so
existing `log.db` files continue to work:

`messages(id, msgId, Time, ChatId, Username, UserId, UserFirstName,
SenderChatId, SenderChatUsername, SenderChatFirstName, ReplyId, ViaBot, Quote,
content, StickerId, StickerEmoji, Photo, Video, Others)`

`Photo` and `Video` store Telegram `file_id`s; `Others` stores the raw message
JSON.

An additional `notes(topic, content, updated_at)` table stores agent notes.

## Photo downloads and vision

For every new message containing a photo, the bot calls `getFile` for the
largest photo size and downloads it from the Telegram file API. Files are
saved as:

```
<PhotoDir>/<chat_id>/<YYYYMMDD_HHMMSS>_<msgId>_<file_unique_id>.<ext>
```

If the destination file already exists, the download is skipped. Photo download
failures are logged and never prevent the message from being stored in SQLite.

When the agent processes a batch of new messages, downloaded photos for those
messages are attached to the prompt as local images (`UserMessageWithImages`),
so multimodal llama.cpp models can see them. Image paths are also stored as
metadata in the session, so later turns can re-attach images that are still on
disk.

## Agent behaviour

- Each monitored chat has an `AgentState` (last seen message id, last human and
  bot timestamps, epoch, wake channel) restored from the latest session state
  snapshot on startup.
- New messages are logged first, then wake the chat worker. The worker sends
  unread messages to the model with tools for notes, chat history search,
  reading messages around a specific message id (`get_messages_around`), web
  fetching, replying, emoji reactions, and `finish_and_sleep`.
- Sessions are append-only JSONL trees under `SessionsDir`; older context is
  summarized with the same local model when it approaches `ContextWindow`.
- **Stale reply guard:** `reply_message` checks by default whether any newer
  message was logged after the current turn started. If so, it does not send
  the reply, reports the situation to the model, and the worker immediately
  starts a new round with the newer messages. Pass `send_right_now = true` only
  when the reply should be sent even if newer messages arrived.
- `react_emoji` sets a Telegram emoji reaction and does not use the stale
  reply guard.

## Tests

```sh
julia --project=. -e 'using Pkg; Pkg.test()'
```

The test suite uses local mock servers, so it does not contact Telegram, the
LLM endpoint, or require a real bot token.
