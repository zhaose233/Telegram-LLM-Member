# tg-log-bot (Julia)

Julia Telegram bot that logs every incoming message into SQLite, downloads
photos and static stickers, and can optionally act as an AI group member backed
by a local OpenAI-compatible LLM (for example llama.cpp `llama-server`).

The project is organized as explicit submodules under `src/`:

| Module | File | Responsibility |
| --- | --- | --- |
| `Utils` | `src/utils.jl` | Small JSON/text helpers |
| `Config` | `src/config.jl` | TOML configuration parsing and validation |
| `Database` | `src/database.jl` | SQLite messages and persistent memories storage |
| `Telegram` | `src/telegram.jl` | Telegram Bot API client |
| `Sessions` | `src/session_manager.jl` | JSONL session tree, state snapshots, and compaction |
| `LLM` | `src/llm.jl` | PromptingTools client wrapper for the local LLM |
| `Agent` | `src/agent.jl` | Agent state, tools, tool-call loop, and vision attachment |
| `Bot` | `src/bot.jl` | Polling loop, logging, sticker processing, and agent workers |

`src/TgLogBot.jl` only wires these modules together and exports the public API.

## Requirements

- Julia 1.10+ (tested with 1.13)
- Packages declared in `Project.toml` / `Manifest.toml`:
  `HTTP`, `JSON3`, `SQLite`, `DBInterface`, `PromptingTools`, `UUIDs`, `Dates`,
  `TOML` (stdlib), and `ImageMagick` (used to convert static WebP stickers to
  PNG for vision models). To reinstall them from scratch:

  ```sh
  julia --project=. -e 'using Pkg; Pkg.instantiate()'
  ```

## Configuration

All settings live in `config.toml`. Copy `config.toml.example` to
`config.toml` and edit it:

```toml
[bot]
token = "YOURTOKEN"
admin = "username"
admin_id = 123456789
database = "log.db"
api_base = "https://api.telegram.org"
download_photos = true
download_stickers = true
photo_dir = "photos"
poll_timeout = 30

[agent]
enabled = true
chat_ids = []
thought_chat_id = ""
system_prompt = """
You are a long-lived member of this Telegram group chat...
"""
max_steps = 8
default_sleep_minutes = 15
max_batch_messages = 20
max_images_per_turn = 4
max_memory_entries = 50
sessions_dir = "sessions"

[llm]
base_url = "http://127.0.0.1:8080/v1"
model = "local-model"
api_key = "not-needed"
timeout = 120
context_window = 8192
reserve_tokens = 2048
keep_recent_tokens = 1800
temperature = 0.7
max_tokens = 1024
```

- `admin_id` (preferred) or `admin` (`@username` / username / numeric chat id)
  receives database/agent error notifications.
- `download_stickers = false` disables downloading static stickers. Animated and
  video stickers are never downloaded for viewing; they are still logged.
- `[agent] enabled = false` keeps the bot in logging-only mode.
- `chat_ids` restricts the agent to specific chats; when empty, all
  groups/supergroups are monitored. Messages are always logged regardless.
- `thought_chat_id` is the fixed channel/chat for the `send_thought` tool. It
  accepts a numeric chat id or `"@username"`; leave empty to disable the tool.
- `max_images_per_turn` limits how many downloaded photos/static stickers are
  attached to one agent turn; set it to `0` to disable vision attachments.
- `max_memory_entries` limits how many persistent memory entries each chat can
  store. Memories are injected into the system prompt on every round.
- `sessions_dir` stores one append-only JSONL session per chat.
- `context_window`, `reserve_tokens`, and `keep_recent_tokens` control automatic
  session compaction (`reserve_tokens + keep_recent_tokens` must be smaller than
  `context_window`).
- `system_prompt` is a normal TOML string, so multiline prompts work naturally
  with `"""..."""`. `config.toml.example` includes the default persona prompt
  with style guidance (short casual replies, no trailing periods, few dashes)
  and tool instructions.

## Running

Start a local llama.cpp server with tool calling and, for vision, a multimodal
model/projector:

```sh
llama-server -m model.gguf --mmproj mmproj.gguf --jinja --port 8080
```

Then run the bot:

```sh
julia --project=. tg-log-bot.jl           # uses ./config.toml
julia --project=. tg-log-bot.jl other.toml # or a custom config path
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

An additional `memories(id, chat_id, topic, content, created_at, updated_at)`
table stores persistent group memories per chat. Every agent round injects the
chat's memories into the effective system prompt, and the agent can update or
delete them with `save_memory` and `delete_memory`.

## Photo and sticker downloads / vision

For every new message containing a photo, the bot calls `getFile` for the
largest photo size and downloads it from the Telegram file API. Static stickers
are downloaded too (animated/video stickers are skipped because they are only
logged). Files are saved under `<photo_dir>/<chat_id>/`:

```
<photo_dir>/<chat_id>/<file_unique_id>.<ext>        # photos
<photo_dir>/<chat_id>/<file_unique_id>.png          # static stickers
```

Static WebP stickers are converted to PNG with ImageMagick so multimodal
models can read them. Files are named by Telegram's `file_unique_id`, so sending
the same photo or sticker again reuses the existing file without re-downloading.
Download failures are logged and never prevent the message from being stored in
SQLite.

When the agent processes a batch of new messages, downloaded photos and static
sticker images for those messages are attached to the prompt as local images
(`UserMessageWithImages`), so multimodal llama.cpp models can see them. Image
paths are also stored as metadata in the session, so later turns can re-attach
images that are still on disk.

## Agent behaviour

- Each monitored chat has an `AgentState` (last seen message id, last human and
  bot timestamps, epoch, wake channel) restored from the latest session state
  snapshot on startup.
- New messages are logged first, then wake the chat worker. The worker sends
  unread messages to the model with tools for notes, chat history search,
  reading messages around a specific message id (`get_messages_around`), web
  fetching, replying, emoji reactions, sending stickers (`send_sticker`), posting
  thoughts to the fixed `thought_chat_id` channel (`send_thought`), and
  `finish_and_sleep`.
- Available agent tools:
  - `reply_message` sends a Telegram text reply and aborts by default if newer
    messages arrived since the turn started (`send_right_now = true` overrides).
  - `react_emoji` adds a single emoji reaction without the stale-reply guard.
  - `send_sticker` sends a sticker by `sticker_id` or resends the sticker from a
    logged message via `from_msg_id`; `reply_to_msg_id` is optional.
  - `send_thought` posts a short musing to the fixed `thought_chat_id` channel.
  - `get_messages_around` reads messages before and after a specific message id.
  - `search_history` searches logged messages by keyword and optional username.
  - `save_memory` / `delete_memory` manage persistent memories; memories are
    automatically injected into the system prompt every round and survive
    restarts.
  - `fetch_web` fetches and extracts text from a public web page.
  - `finish_and_sleep` ends the current round and sets the idle wake timer.
- Sessions are append-only JSONL trees under `sessions_dir`; older context is
  summarized with the same local model when it approaches `context_window`.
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
