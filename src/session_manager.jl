module Sessions

using JSON3
using UUIDs
using Dates
using PromptingTools

const PT = PromptingTools

export SessionManager, SessionStore, open_session, get_session,
       append_message!, append_state!, restore_state, branch_to!,
       active_branch, build_context, estimate_context_tokens,
       maybe_compact!

# ==============================================================================
# 1. Message Serialization Helpers (PromptingTools <-> Portable JSON Dict)
# ==============================================================================

function _symbol_dict(d)::Dict{Symbol,Any}
    isnothing(d) && return Dict{Symbol,Any}()
    return Dict{Symbol,Any}(Symbol(k) => v for (k, v) in pairs(d))
end

function serialize_message(msg::PT.UserMessage)
    return Dict{String,Any}(
        "kind" => "user",
        "content" => string(msg.content),
    )
end

function serialize_message(msg::PT.UserMessageWithImages)
    # Images are stored as local paths in entry metadata, not as base64 data.
    return Dict{String,Any}(
        "kind" => "user",
        "content" => string(msg.content),
    )
end

function serialize_message(msg::PT.AIMessage)
    return Dict{String,Any}(
        "kind" => "ai",
        "content" => isnothing(msg.content) ? "" : string(msg.content),
    )
end

function serialize_message(msg::PT.AIToolRequest)
    calls = [
        Dict{String,Any}(
            "tool_call_id" => string(tc.tool_call_id),
            "name" => isnothing(tc.name) ? "" : string(tc.name),
            "raw" => isnothing(tc.raw) ? "" : string(tc.raw),
            "args" => isnothing(tc.args) ? Dict{String,Any}() :
                     Dict{String,Any}(string(k) => v for (k, v) in tc.args),
        )
        for tc in msg.tool_calls
    ]
    return Dict{String,Any}(
        "kind" => "tool_request",
        "content" => isnothing(msg.content) ? nothing : string(msg.content),
        "tool_calls" => calls,
    )
end

function serialize_message(msg::PT.ToolMessage)
    return Dict{String,Any}(
        "kind" => "tool_result",
        "tool_call_id" => string(msg.tool_call_id),
        "name" => isnothing(msg.name) ? "" : string(msg.name),
        "raw" => isnothing(msg.raw) ? "" : string(msg.raw),
        "args" => isnothing(msg.args) ? Dict{String,Any}() :
                 Dict{String,Any}(string(k) => v for (k, v) in msg.args),
        "content" => isnothing(msg.content) ? "" : string(msg.content),
    )
end

function deserialize_message(d::AbstractDict)::PT.AbstractMessage
    kind = String(d["kind"])
    if kind == "user"
        return PT.UserMessage(String(get(d, "content", "")))
    elseif kind == "ai"
        return PT.AIMessage(; content = String(get(d, "content", "")))
    elseif kind == "tool_request"
        tcs = PT.ToolMessage[
            PT.ToolMessage(;
                content = nothing,
                tool_call_id = String(tc["tool_call_id"]),
                name = String(get(tc, "name", "")),
                raw = String(get(tc, "raw", "")),
                args = _symbol_dict(get(tc, "args", nothing)),
            )
            for tc in get(d, "tool_calls", Any[])
        ]
        raw_content = get(d, "content", nothing)
        return PT.AIToolRequest(;
            content = isnothing(raw_content) ? nothing : String(raw_content),
            tool_calls = tcs,
        )
    elseif kind == "tool_result"
        return PT.ToolMessage(;
            content = String(get(d, "content", "")),
            tool_call_id = String(d["tool_call_id"]),
            name = String(get(d, "name", "")),
            raw = String(get(d, "raw", "")),
            args = _symbol_dict(get(d, "args", nothing)),
        )
    else
        error("Unknown serialized message kind: $kind")
    end
end

# ==============================================================================
# 2. Token Estimator (CJK + English friendly heuristic for 8K llama.cpp)
# ==============================================================================

function estimate_tokens(text::AbstractString)::Int
    isempty(text) && return 0
    # ~2.2 UTF-8 bytes per token balances CJK (3 bytes/char) and ASCII (~4 chars/token).
    return max(1, ceil(Int, ncodeunits(text) / 2.2))
end

function estimate_entry_tokens(entry::Dict{String,Any})::Int
    etype = get(entry, "type", "")
    if etype == "compaction"
        return estimate_tokens(String(get(entry, "summary", ""))) + 24
    elseif etype == "message"
        m = entry["message"]
        kind = String(m["kind"])
        if kind == "tool_request"
            tc_bytes = sum(
                estimate_tokens(string(tc["name"])) + estimate_tokens(string(tc["raw"]))
                for tc in get(m, "tool_calls", Any[]);
                init = 0
            )
            return estimate_tokens(string(something(get(m, "content", ""), ""))) + tc_bytes + 16
        else
            image_tokens = kind == "user" && haskey(m, "images") ? 800 * length(m["images"]) : 0
            return estimate_tokens(string(something(get(m, "content", ""), ""))) + image_tokens + 12
        end
    end
    return 0
end

# ==============================================================================
# 3. Append-only JSONL Tree Session Manager with Auto-Compaction
# ==============================================================================

mutable struct SessionManager
    lock::ReentrantLock
    file_path::String
    session_id::String
    chat_id::Int
    entries::Vector{Dict{String,Any}}
    by_id::Dict{String,Int}
    leaf_id::Union{Nothing,String}
end

mutable struct SessionStore
    lock::ReentrantLock
    dir::String
    sessions::Dict{Int,SessionManager}
end

SessionStore(dir::AbstractString) =
    SessionStore(ReentrantLock(), String(dir), Dict{Int,SessionManager}())

_new_entry_id() = string(uuid4())[1:8]

function _append_jsonl!(sm::SessionManager, entry::Dict{String,Any})
    mkpath(dirname(sm.file_path))
    open(sm.file_path, "a") do io
        JSON3.write(io, entry)
        write(io, '\n')
        flush(io)
    end
    push!(sm.entries, entry)
    sm.by_id[String(entry["id"])] = length(sm.entries)
    sm.leaf_id = String(entry["id"])
    return entry
end

"""
Open an existing JSONL session for `chat_id`, or create a new one if absent.
"""
function open_session(chat_id::Int; dir::AbstractString = "sessions")::SessionManager
    path = joinpath(dir, "chat_$(chat_id).jsonl")
    entries = Dict{String,Any}[]
    by_id = Dict{String,Int}()
    leaf_id = nothing
    session_id = string(uuid4())

    if isfile(path)
        for raw_line in eachline(path)
            line = strip(raw_line)
            isempty(line) && continue
            try
                obj = JSON3.read(line, Dict{String,Any})
                if get(obj, "type", "") == "session"
                    session_id = String(get(obj, "id", session_id))
                    continue
                end
                if haskey(obj, "id")
                    push!(entries, obj)
                    eid = String(obj["id"])
                    by_id[eid] = length(entries)
                    leaf_id = eid
                end
            catch e
                # Ignore a truncated trailing line caused by an unexpected crash.
                @warn "Skipping corrupted JSONL line in $path" exception=e
            end
        end
    else
        mkpath(dir)
        header = Dict{String,Any}(
            "type" => "session",
            "version" => 1,
            "id" => session_id,
            "chat_id" => chat_id,
            "timestamp" => string(now()),
        )
        open(path, "w") do io
            JSON3.write(io, header)
            write(io, '\n')
            flush(io)
        end
    end

    return SessionManager(ReentrantLock(), path, session_id, chat_id, entries, by_id, leaf_id)
end

"""
Return (and lazily open) the session for `chat_id` from a `SessionStore`.
"""
function get_session(store::SessionStore, chat_id::Int)::SessionManager
    return lock(store.lock) do
        get!(store.sessions, chat_id) do
            open_session(chat_id; dir = store.dir)
        end
    end
end

function append_message!(sm::SessionManager, msg::PT.AbstractMessage;
                         images::AbstractVector{<:AbstractString} = String[])::String
    return lock(sm.lock) do
        serialized = serialize_message(msg)
        if msg isa PT.UserMessage && !isempty(images)
            serialized["images"] = String[String(p) for p in images]
        end
        payload = Dict{String,Any}(
            "type" => "message",
            "id" => _new_entry_id(),
            "parentId" => sm.leaf_id,
            "timestamp" => string(now()),
            "message" => serialized,
        )
        _append_jsonl!(sm, payload)
        String(payload["id"])
    end
end

"""
Append a JSON-serializable state snapshot entry to the session.
"""
function append_state!(sm::SessionManager, snapshot::AbstractDict)::String
    return lock(sm.lock) do
        state_dict = Dict{String,Any}(String(k) => v for (k, v) in pairs(snapshot))
        payload = Dict{String,Any}(
            "type" => "state",
            "id" => _new_entry_id(),
            "parentId" => sm.leaf_id,
            "timestamp" => string(now()),
            "state" => state_dict,
        )
        _append_jsonl!(sm, payload)
        String(payload["id"])
    end
end

"""
Return the most recent state snapshot on the active branch, or `nothing`.
"""
function restore_state(sm::SessionManager)::Union{Dict{String,Any},Nothing}
    branch = active_branch(sm)
    idx = findlast(e -> get(e, "type", "") == "state", branch)
    isnothing(idx) && return nothing
    raw = branch[idx]["state"]
    return Dict{String,Any}(String(k) => v for (k, v) in pairs(raw))
end

"""
Switch active leaf to an earlier entry ID (in-place tree branching).
"""
function branch_to!(sm::SessionManager, entry_id::String)
    lock(sm.lock) do
        haskey(sm.by_id, entry_id) || error("Entry ID '$entry_id' not found in session.")
        sm.leaf_id = entry_id
    end
    return sm
end

"""
Walk backward from `leaf_id` via `parentId` to reconstruct the active branch root-to-leaf.
"""
function active_branch(sm::SessionManager)::Vector{Dict{String,Any}}
    return lock(sm.lock) do
        path = Dict{String,Any}[]
        cur = sm.leaf_id
        visited = Set{String}()
        while !isnothing(cur) && haskey(sm.by_id, cur) && !(cur in visited)
            push!(visited, cur)
            entry = sm.entries[sm.by_id[cur]]
            push!(path, entry)
            cur = get(entry, "parentId", nothing)
            cur = isnothing(cur) ? nothing : String(cur)
        end
        reverse!(path)
        return path
    end
end

# ==============================================================================
# 4. Context Reconstruction & Auto-Compaction
# ==============================================================================

"""
Build the `Vector{PT.AbstractMessage}` to send to `aitools` from the active branch,
automatically applying the latest compaction summary if present.
"""
function build_context(sm::SessionManager, system_prompt::AbstractString)::Vector{PT.AbstractMessage}
    branch = active_branch(sm)
    conv = PT.AbstractMessage[PT.SystemMessage(String(system_prompt))]

    comp_idx = findlast(e -> get(e, "type", "") == "compaction", branch)
    start_idx = 1

    if !isnothing(comp_idx)
        comp = branch[comp_idx]
        summary = String(get(comp, "summary", ""))
        if !isempty(summary)
            # Emit summary as a UserMessage for broad compatibility with llama.cpp Jinja templates.
            push!(conv, PT.UserMessage("[Previous Conversation Summary]\n" * summary))
        end

        kept_id = String(get(comp, "firstKeptEntryId", ""))
        kept_pos = findfirst(i -> String(branch[i]["id"]) == kept_id, 1:comp_idx)
        start_idx = isnothing(kept_pos) ? (comp_idx + 1) : kept_pos
    end

    for i in start_idx:length(branch)
        entry = branch[i]
        get(entry, "type", "") == "message" || continue
        raw = entry["message"]
        # Ignore malformed assistant entries from old sessions (for example an
        # empty tool request written before this was filtered out).
        if get(raw, "kind", "") == "tool_request" &&
           isempty(get(raw, "tool_calls", Any[]))
            continue
        end
        msg = deserialize_message(raw)
        # Re-attach downloaded photos to the user turn that referenced them.
        if msg isa PT.UserMessage && haskey(raw, "images")
            paths = String[]
            for p in raw["images"]
                path = String(p)
                isfile(path) && push!(paths, path)
            end
            if !isempty(paths)
                try
                    msg = PT.UserMessageWithImages(String(msg.content); image_path = paths)
                catch e
                    @warn "Failed to attach session images" exception=e
                end
            end
        end
        # Defensive guard: never start replay with an orphaned ToolMessage.
        if length(conv) == 1 && msg isa PT.ToolMessage
            continue
        end
        # Skip consecutive assistant messages left by older corrupted sessions.
        prev = length(conv) > 1 ? conv[end] : nothing
        if (msg isa PT.AIMessage || msg isa PT.AIToolRequest) &&
           (prev isa PT.AIMessage || prev isa PT.AIToolRequest)
            continue
        end
        push!(conv, msg)
    end

    return conv
end

function estimate_context_tokens(sm::SessionManager, system_prompt::AbstractString)::Int
    branch = active_branch(sm)
    total = estimate_tokens(system_prompt) + 32
    comp_idx = findlast(e -> get(e, "type", "") == "compaction", branch)
    start_idx = 1

    if !isnothing(comp_idx)
        total += estimate_entry_tokens(branch[comp_idx])
        kept_id = String(get(branch[comp_idx], "firstKeptEntryId", ""))
        kept_pos = findfirst(i -> String(branch[i]["id"]) == kept_id, 1:comp_idx)
        start_idx = isnothing(kept_pos) ? (comp_idx + 1) : kept_pos
    end

    for i in start_idx:length(branch)
        get(branch[i], "type", "") == "message" || continue
        total += estimate_entry_tokens(branch[i])
    end
    return total
end

function _is_safe_cut_point(entry::Dict{String,Any})::Bool
    get(entry, "type", "") == "message" || return false
    msg = entry["message"]
    kind = String(msg["kind"])
    # Never cut at `tool_result` (which would orphan it from its `tool_request`).
    kind == "tool_request" && return !isempty(get(msg, "tool_calls", Any[]))
    return kind == "user" || kind == "ai"
end

function _format_entry_for_summary(entry::Dict{String,Any})::String
    get(entry, "type", "") == "message" || return ""
    m = entry["message"]
    kind = String(m["kind"])
    if kind == "user"
        return "User: " * String(get(m, "content", ""))
    elseif kind == "ai"
        return "Assistant: " * String(get(m, "content", ""))
    elseif kind == "tool_request"
        tool_calls = get(m, "tool_calls", Any[])
        isempty(tool_calls) && return ""
        calls = join(["$(tc["name"])($(tc["raw"]))" for tc in tool_calls], "; ")
        return "Assistant ToolCall: " * calls
    elseif kind == "tool_result"
        txt = String(get(m, "content", ""))
        clipped = length(txt) > 300 ? first(txt, 300) * "..." : txt
        return "ToolResult($(get(m, "name", ""))): " * clipped
    end
    return ""
end

"""
Check if active context exceeds `context_window - reserve_tokens`.
If so, summarize older entries with the provided `summarize(prompt)::String`
callback and append a `compaction` entry.
"""
function maybe_compact!(
    sm::SessionManager,
    system_prompt::AbstractString,
    summarize::Function;
    context_window::Int = 8192,
    reserve_tokens::Int = 2048,
    keep_recent_tokens::Int = 1800,
    force::Bool = false
)::Bool
    tokens_before = estimate_context_tokens(sm, system_prompt)
    threshold = context_window - reserve_tokens
    (!force && tokens_before <= threshold) && return false

    branch = active_branch(sm)
    prev_comp_idx = findlast(e -> get(e, "type", "") == "compaction", branch)

    # Determine the lower bound index for summarization (incremental on repeated compactions).
    span_start = 1
    prev_summary = ""
    if !isnothing(prev_comp_idx)
        prev_summary = String(get(branch[prev_comp_idx], "summary", ""))
        prev_kept_id = String(get(branch[prev_comp_idx], "firstKeptEntryId", ""))
        prev_kept_pos = findfirst(i -> String(branch[i]["id"]) == prev_kept_id, 1:prev_comp_idx)
        span_start = isnothing(prev_kept_pos) ? (prev_comp_idx + 1) : prev_kept_pos
    end

    # Walk backward from the leaf to select `firstKeptEntryId` keeping ~`keep_recent_tokens`.
    acc_tokens = 0
    cut_idx = nothing
    for i in length(branch):-1:(span_start + 1)
        entry = branch[i]
        acc_tokens += estimate_entry_tokens(entry)
        if acc_tokens >= keep_recent_tokens && _is_safe_cut_point(entry)
            cut_idx = i
            break
        end
    end

    # If no safe cut point found with enough savings, fall back to the earliest safe cut point near tail.
    if isnothing(cut_idx)
        for i in max(span_start + 1, length(branch) - 2):length(branch)
            if _is_safe_cut_point(branch[i])
                cut_idx = i
                break
            end
        end
    end
    isnothing(cut_idx) && return false

    # Collect entries from `span_start` up to `cut_idx - 1` (skipping old compaction markers).
    lines = String[]
    for i in span_start:(cut_idx - 1)
        s = _format_entry_for_summary(branch[i])
        !isempty(s) && push!(lines, s)
    end
    isempty(lines) && return false

    transcript = join(lines, "\n")
    # Guard summarizer input length so it fits comfortably in an 8K window.
    if length(transcript) > 9000
        transcript = "...(earlier lines truncated)\n" * last(transcript, 9000)
    end

    prompt = if isempty(prev_summary)
        """
        Summarize the following group chat and agent interaction log concisely in Chinese (under 400 words).
        Preserve:
        1. Active topics, user requests, and decisions made.
        2. Important facts about group members or saved notes.
        3. Unresolved follow-ups or pending tasks.

        [Conversation Log]
        $transcript
        """
    else
        """
        Update and merge the previous summary with the newly elapsed conversation log concisely in Chinese (under 450 words).
        Preserve key facts, member traits, decisions, and pending tasks; drop stale chatter.

        [Previous Summary]
        $prev_summary

        [New Conversation Log]
        $transcript
        """
    end

    summary_text = strip(String(summarize(prompt)))

    first_kept_id = String(branch[cut_idx]["id"])
    comp_entry = Dict{String,Any}(
        "type" => "compaction",
        "id" => _new_entry_id(),
        "parentId" => sm.leaf_id,
        "timestamp" => string(now()),
        "summary" => summary_text,
        "firstKeptEntryId" => first_kept_id,
        "tokensBefore" => tokens_before,
    )

    lock(sm.lock) do
        _append_jsonl!(sm, comp_entry)
    end
    return true
end

end # module Sessions
