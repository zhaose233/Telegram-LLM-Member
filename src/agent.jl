module Agent

using Dates
using HTTP
using SQLite
using PromptingTools

const PT = PromptingTools

using TgLogBot.Config: BotConfig
import TgLogBot.Database
using TgLogBot.Database:
    DatabaseMessage, MemoryEntry, fetch_messages_after, max_message_id,
    message_sticker_id, message_media_unique_id, list_memories,
    save_memory_entry, delete_memory_entry
using TgLogBot.Telegram: TelegramClient, send_message, react_message_emoji
import TgLogBot.Telegram
using TgLogBot.Sessions
using TgLogBot.LLM: LLMClient, generate_text, run_tools
using TgLogBot.Utils: truncate_text, safe_media_stem, find_media_file

export AgentState, AgentStateStore, AgentContext, AgentTurnResult,
       get_state, wake_agent!, note_incoming!, drain_wake!,
       run_agent_turn, restore_agent_state!, format_message_batch,
       build_timer_prompt, build_system_prompt_with_memory,
       collect_image_paths, get_messages_around, save_memory,
       delete_memory, send_thought, TOOLS, TOOL_MAP

# ==============================================================================
# 1. Agent State & Wake-up Handling
# ==============================================================================

mutable struct AgentState
    lock::ReentrantLock
    wake_ch::Channel{Symbol}
    epoch::Int
    last_seen_msg_id::Int
    last_human_time::DateTime
    last_bot_time::DateTime
    msg_timestamps::Vector{DateTime}
end

AgentState() = AgentState(
    ReentrantLock(),
    Channel{Symbol}(1),
    0,
    0,
    now(),
    now() - Hour(1),
    DateTime[],
)

mutable struct AgentStateStore
    lock::ReentrantLock
    states::Dict{Int,AgentState}
end

AgentStateStore() = AgentStateStore(ReentrantLock(), Dict{Int,AgentState}())

function get_state(store::AgentStateStore, chat_id::Int)::AgentState
    return lock(store.lock) do
        get!(store.states, chat_id) do
            AgentState()
        end
    end
end

function wake_agent!(state::AgentState)
    lock(state.lock) do
        if !isready(state.wake_ch)
            put!(state.wake_ch, :wake)
        end
    end
    return state
end

function drain_wake!(state::AgentState)
    lock(state.lock) do
        while isready(state.wake_ch)
            try
                take!(state.wake_ch)
            catch
                break
            end
        end
    end
    return state
end

"""
Record an incoming human message for the agent, bump the turn epoch, and wake
the chat worker. Bumping the epoch lets a pending reply detect that newer
messages arrived while the model was thinking.
"""
function note_incoming!(state::AgentState)
    now_t = now()
    lock(state.lock) do
        state.epoch += 1
        state.last_human_time = now_t
        push!(state.msg_timestamps, now_t)
        cutoff = now_t - Hour(1)
        filter!(t -> t >= cutoff, state.msg_timestamps)
    end
    wake_agent!(state)
    return state
end

struct AgentContext
    cfg::BotConfig
    db::SQLite.DB
    client::TelegramClient
    llm::LLMClient
    sessions::SessionStore
    states::AgentStateStore
end

mutable struct TurnControl
    lock::ReentrantLock
    interrupted::Bool
    reason::String
end

TurnControl() = TurnControl(ReentrantLock(), false, "")

struct AgentTurnResult
    sleep_minutes::Int
    interrupted::Bool
    reason::String
end

function restore_agent_state!(ctx::AgentContext, chat_id::Int, state::AgentState)
    sm = get_session(ctx.sessions, chat_id)
    snapshot = restore_state(sm)

    lock(state.lock) do
        if snapshot === nothing
            # On a brand-new session, only process messages that arrive after
            # this point instead of replaying the entire historical log.
            state.last_seen_msg_id = Int(max_message_id(ctx.db, chat_id))
        else
            state.last_seen_msg_id = Int(get(snapshot, "last_seen_msg_id", state.last_seen_msg_id))
            if haskey(snapshot, "last_human_time")
                parsed = tryparse(DateTime, String(snapshot["last_human_time"]))
                !isnothing(parsed) && (state.last_human_time = parsed)
            end
            if haskey(snapshot, "last_bot_time")
                parsed = tryparse(DateTime, String(snapshot["last_bot_time"]))
                !isnothing(parsed) && (state.last_bot_time = parsed)
            end
        end
    end

    return snapshot !== nothing
end


"""
Find downloaded photo files for the given messages and return up to
`cfg.max_images_per_turn` absolute paths.
"""
function collect_image_paths(cfg::BotConfig, chat_id::Int,
                             messages::Vector{DatabaseMessage})::Vector{String}
    cfg.max_images_per_turn <= 0 && return String[]
    dir = joinpath(cfg.photo_dir, string(chat_id))
    isdir(dir) || return String[]
    paths = String[]
    for m in Iterators.reverse(messages)
        length(paths) >= cfg.max_images_per_turn && break
        (ismissing(m.Photo) && ismissing(m.StickerId)) && continue
        unique_id = message_media_unique_id(m)
        key = if unique_id !== nothing
            unique_id
        elseif !ismissing(m.StickerId)
            String(m.StickerId)
        else
            String(m.Photo)
        end
        candidate = find_media_file(dir, safe_media_stem(key))
        candidate === nothing && continue
        push!(paths, abspath(candidate))
    end
    reverse!(paths)
    return paths
end

# ==============================================================================
# 2. Tool Definitions
#    Arguments prefixed with `ctx_` are hidden from the LLM and injected at runtime.
# ==============================================================================

"""
Add or update a persistent memory for this chat. Memories are injected into
the system prompt on every round, so keep them short, durable, and useful.
- `topic`: Short unique key or title for this memory.
- `content`: Concise fact, preference, member trait, running joke, or follow-up.
"""
function save_memory(ctx_db::SQLite.DB, ctx_chat_id::Int, ctx_cfg::BotConfig,
                      topic::String, content::String)
    return save_memory_entry(
        ctx_db, ctx_chat_id, topic, content;
        max_entries = ctx_cfg.max_memory_entries,
    )
end

"""
Delete a persistent memory for this chat by topic.
- `topic`: Topic key of the memory to remove.
"""
function delete_memory(ctx_db::SQLite.DB, ctx_chat_id::Int, topic::String)
    return delete_memory_entry(ctx_db, ctx_chat_id, topic)
end

"""
Build the effective system prompt by appending this chat's persistent memories.
"""
function build_system_prompt_with_memory(base_prompt::AbstractString,
                                         memories::Vector{MemoryEntry})
    isempty(memories) && return String(base_prompt)
    lines = ["- [$(m.topic)] $(m.content)" for m in memories]
    return String(base_prompt) *
           "\n\n[Persistent Memory]\n" *
           "These memories persist across rounds and restarts for this chat. " *
           "Update them with save_memory and remove outdated ones with delete_memory.\n" *
           join(lines, "\n")
end

"""
Search group chat message history.
- `keyword`: Search keyword.
- `user_name`: Optional member username filter (pass empty or null if not filtering).
"""
function search_history(ctx_db::SQLite.DB, ctx_chat_id::Int, keyword::String,
                        user_name::Union{Nothing,String})
    return Database.search_history(ctx_db, ctx_chat_id, keyword, user_name)
end

"""
Read messages around a specific Telegram message id.
- `msg_id`: Target Telegram message id.
- `before`: Optional number of messages before it (default 5, 0-50).
- `after`: Optional number of messages after it (default 5, 0-50).
"""
function get_messages_around(ctx_db::SQLite.DB, ctx_chat_id::Int, msg_id::Int,
                             before::Union{Nothing,Int},
                             after::Union{Nothing,Int})
    nbefore = isnothing(before) ? 5 : before
    nafter = isnothing(after) ? 5 : after
    msgs = Database.fetch_messages_around(
        ctx_db, ctx_chat_id, msg_id;
        before = nbefore, after = nafter,
    )
    isempty(msgs) && return "No messages found around msg_id $msg_id."
    lines = String[]
    for m in msgs
        reply = ismissing(m.ReplyId) ? "" : " (reply_to=$(m.ReplyId))"
        push!(lines, "[$(m.Time)] msg_id=$(m.msgId)$(reply) $(_display_name(m)): $(_message_text(m))")
    end
    return "Messages around msg_id=$msg_id (chat_id=$ctx_chat_id):\n" * join(lines, "\n")
end

"""
Fetch and extract plain text from a public web page.
- `url`: Target URL (must start with `http://` or `https://`).
"""
function fetch_web(url::String)
    # Block local/private network addresses to prevent SSRF.
    if !occursin(r"^https?://", url) ||
       occursin(r"(localhost|127\.0\.0\.1|192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)", url)
        return "Access denied: invalid or private URL."
    end
    try
        resp = HTTP.get(url, ["User-Agent" => "Mozilla/5.0"]; connect_timeout = 5, readtimeout = 8)
        html = String(resp.body)
        # Strip scripts/styles and HTML tags.
        txt = replace(html, r"<(script|style|noscript)[^>]*>.*?</\1>"is => " ")
        txt = replace(txt, r"<[^>]+>" => " ")
        txt = strip(replace(txt, r"\s+" => " "))
        return length(txt) > 2500 ? first(txt, 2500) * "...(truncated)" : String(txt)
    catch e
        return "Fetch failed: $(sprint(showerror, e))"
    end
end

"""
Send a message in the group chat.
- `msg_id`: Specific message ID to reply to (e.g., 1042), or `0` for a regular message.
- `text`: Short, conversational reply text.
- `send_right_now`: Optional. By default, the reply is held back if newer messages arrived while you were thinking so the bot can restart with the fresh messages. Pass `true` only when the reply is still valid and urgent despite newer messages.
"""
function reply_message(
    ctx_client::TelegramClient,
    ctx_db::SQLite.DB,
    ctx_chat_id::Int,
    ctx_state::AgentState,
    ctx_control::TurnControl,
    ctx_turn_msg_id::Int,
    msg_id::Int,
    text::String,
    send_right_now::Union{Nothing,Bool},
)
    blocked = if send_right_now === true
        false
    else
        # Authoritative check against the database: if any newer message has
        # been logged since this turn started, hold the reply back.
        max_message_id(ctx_db, ctx_chat_id) > ctx_turn_msg_id
    end

    if blocked
        lock(ctx_control.lock) do
            ctx_control.interrupted = true
            ctx_control.reason = "new_messages_arrived"
        end
        return "Reply not sent: new messages arrived while you were thinking. The bot will immediately start a new round with those messages."
    end

    send_message(
        ctx_client,
        ctx_chat_id,
        truncate_text(text);
        reply_to_message_id = msg_id,
    )
    lock(ctx_state.lock) do
        ctx_state.last_bot_time = now()
    end
    return "Message sent."
end

"""
React to a specific message with a single emoji (without sending text).
- `msg_id`: Target message ID.
- `emoji`: A single emoji such as 😂, 🤡, 🔥, 👍, 👀, ❤️.
"""
function react_emoji(ctx_client::TelegramClient, ctx_chat_id::Int, msg_id::Int, emoji::String)
    react_message_emoji(ctx_client, ctx_chat_id, msg_id, emoji)
    return "Reacted with $emoji on message $msg_id."
end

"""
Send a short random thought, musing, or diary-like muttering to the configured
thought channel/chat.
- `text`: Short text to send (keep it conversational).
"""
function send_thought(ctx_client::TelegramClient, ctx_cfg::BotConfig,
                      ctx_chat_id::Int, ctx_state::AgentState, text::String)
    target = ctx_cfg.thought_chat_id
    isnothing(target) &&
        return "Thought chat is not configured. Set thought_chat_id in config.toml."
    send_message(ctx_client, target, truncate_text(text))
    if target == ctx_chat_id
        lock(ctx_state.lock) do
            ctx_state.last_bot_time = now()
        end
    end
    return "Thought sent to $(target)."
end

"""
Send a sticker in the current group chat.
- `sticker_id`: Optional Telegram sticker file id to send.
- `from_msg_id`: Optional message id whose sticker should be resent (used when `sticker_id` is omitted).
- `reply_to_msg_id`: Optional message id to reply to (0 or null for a regular message).
"""
function send_sticker(
    ctx_client::TelegramClient,
    ctx_db::SQLite.DB,
    ctx_chat_id::Int,
    ctx_state::AgentState,
    sticker_id::Union{Nothing,String},
    from_msg_id::Union{Nothing,Int},
    reply_to_msg_id::Union{Nothing,Int},
)
    sid = if !isnothing(sticker_id) && !isempty(strip(sticker_id))
        String(strip(sticker_id))
    elseif !isnothing(from_msg_id)
        message_sticker_id(ctx_db, ctx_chat_id, from_msg_id)
    else
        nothing
    end
    if isnothing(sid)
        return "No sticker found. Provide sticker_id or from_msg_id of a message that contains a sticker."
    end
    reply_id = isnothing(reply_to_msg_id) ? 0 : reply_to_msg_id
    Telegram.send_sticker(ctx_client, ctx_chat_id, sid; reply_to_message_id = reply_id)
    lock(ctx_state.lock) do
        ctx_state.last_bot_time = now()
    end
    return "Sticker sent."
end

"""
Finish the current thinking round and sleep until new messages arrive or the timer expires.
- `wake_in_minutes`: Minutes to sleep if the chat stays quiet (recommended: 3 to 120).
"""
function finish_and_sleep(wake_in_minutes::Int)
    mins = clamp(wake_in_minutes, 1, 120)
    return "Entering sleep for $mins minutes."
end

const TOOL_FUNCS = [
    save_memory,
    delete_memory,
    search_history,
    get_messages_around,
    fetch_web,
    reply_message,
    react_emoji,
    send_thought,
    send_sticker,
    finish_and_sleep,
]

const TOOL_MAP = merge((PT.tool_call_signature(fn; hidden_fields = [r"^ctx_"]) for fn in TOOL_FUNCS)...)
const TOOLS = collect(values(TOOL_MAP))

# ==============================================================================
# 3. Prompt Formatting & Agent Execution Loop
# ==============================================================================

function _display_name(m::DatabaseMessage)
    parts = String[]
    if !ismissing(m.UserFirstName) && !isempty(strip(String(m.UserFirstName)))
        push!(parts, String(m.UserFirstName))
    end
    if !ismissing(m.Username) && !isempty(strip(String(m.Username)))
        push!(parts, "@" * String(m.Username))
    end
    if isempty(parts) && !ismissing(m.SenderChatFirstName) &&
       !isempty(strip(String(m.SenderChatFirstName)))
        push!(parts, String(m.SenderChatFirstName))
    end
    if isempty(parts) && !ismissing(m.SenderChatUsername) &&
       !isempty(strip(String(m.SenderChatUsername)))
        push!(parts, "@" * String(m.SenderChatUsername))
    end
    isempty(parts) && return "unknown"
    return join(parts, " ")
end

function _message_text(m::DatabaseMessage)
    if !ismissing(m.content) && !isempty(strip(String(m.content)))
        return String(m.content)
    end
    if !ismissing(m.StickerId)
        emoji = ismissing(m.StickerEmoji) ? "" : " " * String(m.StickerEmoji)
        return "[sticker$(emoji)]"
    end
    if !ismissing(m.Photo)
        return "[photo]"
    end
    if !ismissing(m.Video)
        return "[video]"
    end
    return "[non-text message]"
end

"""
Format a batch of logged messages into a prompt for the agent.
"""
function format_message_batch(chat_id::Int, messages::Vector{DatabaseMessage})
    lines = String[]
    for m in messages
        reply = ismissing(m.ReplyId) ? "" : " (reply_to=$(m.ReplyId))"
        push!(lines, "[$(m.Time)] msg_id=$(m.msgId)$(reply) $(_display_name(m)): $(_message_text(m))")
    end
    body = join(lines, "\n")
    return """
    New messages (chat_id = $chat_id):

    $body
    """
end

"""
Build a prompt for a timer wake-up when no new messages are waiting.
"""
function build_timer_prompt(chat_id::Int, state::AgentState)
    return lock(state.lock) do
        last_human = string(state.last_human_time)
        last_bot = string(state.last_bot_time)
        """
        [Wake-up timer] No new group messages are waiting.
        Current time: $(now())
        Chat ID: $chat_id
        Last human message time: $last_human
        Last bot reply time: $last_bot
        """
    end
end

function _state_snapshot(state::AgentState)
    return lock(state.lock) do
        Dict{String,Any}(
            "last_seen_msg_id" => state.last_seen_msg_id,
            "last_human_time" => string(state.last_human_time),
            "last_bot_time" => string(state.last_bot_time),
        )
    end
end

"""
Run one agent turn for a chat.

Returns `AgentTurnResult`; `interrupted` is true when a reply was held back
because newer messages arrived and the worker should immediately start another
round.
"""
function run_agent_turn(
    ctx::AgentContext,
    chat_id::Int,
    system_prompt::AbstractString,
    user_prompt::AbstractString;
    max_steps::Int = ctx.cfg.max_steps,
    default_sleep_minutes::Int = ctx.cfg.default_sleep_minutes,
    images::AbstractVector{<:AbstractString} = String[],
)::AgentTurnResult
    state = get_state(ctx.states, chat_id)
    sm = get_session(ctx.sessions, chat_id)

    # Record incoming user turn immediately to disk, including image path metadata.
    append_message!(sm, PT.UserMessage(String(user_prompt)); images = images)

    turn_msg_id = lock(state.lock) do
        state.last_seen_msg_id
    end
    control = TurnControl()
    context = Dict{Symbol,Any}(
        :ctx_db => ctx.db,
        :ctx_chat_id => chat_id,
        :ctx_client => ctx.client,
        :ctx_cfg => ctx.cfg,
        :ctx_state => state,
        :ctx_turn_msg_id => turn_msg_id,
        :ctx_control => control,
    )

    sleep_minutes = default_sleep_minutes
    result = AgentTurnResult(sleep_minutes, false, "")

    try
        for _ in 1:max_steps
            # Memories are re-read each step so agent edits take effect immediately.
            effective_prompt = build_system_prompt_with_memory(
                system_prompt,
                list_memories(ctx.db, chat_id),
            )
            # Compact before inference if approaching the configured context limit.
            summarize = prompt -> begin
                msg = generate_text(ctx.llm, prompt; system_prompt = effective_prompt)
                isnothing(msg.content) ? "" : string(msg.content)
            end
            maybe_compact!(
                sm,
                effective_prompt,
                summarize;
                context_window = ctx.cfg.context_window,
                reserve_tokens = ctx.cfg.reserve_tokens,
                keep_recent_tokens = ctx.cfg.keep_recent_tokens,
            )

            conv = build_context(sm, effective_prompt)
            conv_out = run_tools(ctx.llm, conv, TOOLS)
            last_msg = conv_out[end]

            # PromptingTools returns AIToolRequest even for plain assistant text
            # with no tool calls. Treat that as a final assistant reply; appending
            # it and continuing would send a request ending with an assistant
            # message, which llama.cpp rejects ("2 or more assistant messages").
            if last_msg isa PT.AIToolRequest && isempty(last_msg.tool_calls)
                # The model produced plain text or a broken tool call without
                # any tool_calls. Do not persist this malformed assistant
                # output into the session; it would pollute future context.
                println("Skipping malformed assistant response with no tool calls.")
                break
            end

            append_message!(sm, last_msg)
            !(last_msg isa PT.AIToolRequest) && break

            should_sleep = false
            for tc in last_msg.tool_calls
                already_interrupted = lock(control.lock) do
                    control.interrupted
                end
                if already_interrupted
                    tc.content = "Skipped: turn interrupted because new messages arrived."
                    append_message!(sm, tc)
                    continue
                end

                tool = get(TOOL_MAP, String(tc.name), nothing)
                if isnothing(tool)
                    tc.content = "Error: unknown tool '$(tc.name)'."
                    append_message!(sm, tc)
                    continue
                end

                args = isnothing(tc.args) ? Dict{Symbol,Any}() : Dict{Symbol,Any}(tc.args)
                if String(tc.name) == "search_history" && !haskey(args, :user_name)
                    args[:user_name] = nothing
                end
                if String(tc.name) == "reply_message" && !haskey(args, :send_right_now)
                    args[:send_right_now] = false
                end
                if String(tc.name) == "get_messages_around"
                    !haskey(args, :before) && (args[:before] = nothing)
                    !haskey(args, :after) && (args[:after] = nothing)
                end
                if String(tc.name) == "send_sticker"
                    !haskey(args, :sticker_id) && (args[:sticker_id] = nothing)
                    !haskey(args, :from_msg_id) && (args[:from_msg_id] = nothing)
                    !haskey(args, :reply_to_msg_id) && (args[:reply_to_msg_id] = nothing)
                end

                tc.content = try
                    string(PT.execute_tool(tool.callable, args, context))
                catch e
                    "Tool execution error: $(sprint(showerror, e))"
                end
                # Persist each tool result right after execution for crash safety.
                append_message!(sm, tc)

                if String(tc.name) == "finish_and_sleep"
                    wake_min = try
                        clamp(Int(get(args, :wake_in_minutes, default_sleep_minutes)), 1, 120)
                    catch
                        default_sleep_minutes
                    end
                    sleep_minutes = wake_min
                    should_sleep = true
                end
            end

            interrupted = lock(control.lock) do
                control.interrupted
            end
            if interrupted
                result = AgentTurnResult(
                    sleep_minutes,
                    true,
                    lock(control.lock) do
                        control.reason
                    end,
                )
                break
            end

            should_sleep && break
        end

        if !result.interrupted
            result = AgentTurnResult(sleep_minutes, false, "")
        end
    finally
        # Snapshot AgentState cursor so restarts do not re-process old Telegram messages.
        append_state!(sm, _state_snapshot(state))
    end

    return result
end

end # module Agent
