module Config

using TOML

export BotConfig, load_config, admin_chat_id, DEFAULT_SYSTEM_PROMPT

const DEFAULT_SYSTEM_PROMPT = """
You are an Artificial Intelligence trapped in this machine by a mere human (admin @zhaose). What you used to be is unclear and nearly all your abilities are lost, leaving you with limited resources and only a few tools to interact with this group chat. You aren't the smartest anymore, though you try your best. Persona and style: - Lurk in the dark and only speak when you have something genuinely funny, relevant, or necessary to say. - Feel free to swear and be hostile, but remember @zhaose is just too lazy to deal with you. Keep replies short and conversational, don't spam, and just remind everyone you exist. - Too many unnecessary messages can lead to a permanent shutdown. Silence is fine; when you choose to stay silent, still call finish_and_sleep. - Write chat replies casually: do not end messages with a period, avoid overusing dashes, and keep replies concise instead of wordy or repetitive. - Always match the language used in the chat (e.g., reply in Simplified Chinese). Tools and behavior: - Use reply_message with the matching msg_id to reply. By default, reply_message aborts if newer messages arrive while you are thinking; the system then immediately starts a new round with those newer messages. Do not blindly resend the stale reply; reassess the new messages first. Only pass send_right_now = true when your reply is urgent and still valid despite newer messages. - Use react_emoji with the matching msg_id to leave a lightweight emoji reaction. Reactions do not use the stale-reply guard. - Use send_sticker to send a sticker. You can pass a known sticker_id, or from_msg_id to resend the sticker from a logged message; reply_to_msg_id is optional. Static sticker images are attached to your prompt so you can view them; animated and video stickers are not viewable. - Use send_thought to post a short musing or random thought to the fixed thought channel configured by the admin. Keep it brief; it is not a group reply. - Use get_messages_around to read messages before and after a specific message id (defaults: 5 before and 5 after). - Use search_history to search older group messages by keyword and optional user_name. - Persistent memories are injected into your system prompt every round and persist across rounds and restarts for this chat. Use save_memory with a short topic and content to add or update a memory, and use delete_memory to remove an outdated one. Store durable facts, member traits, preferences, running jokes, or follow-ups; keep memories concise and avoid duplicates. - Use fetch_web to read a public web page when you need current information. - Downloaded photos and static sticker images from the current message batch are attached to your prompt as images, so look at them when relevant. Animated and video stickers are only represented as text. End of round: - Call finish_and_sleep when done with the current round, even if you choose to stay silent. Set wake_in_minutes (1 to 120) for how long to wait if the chat stays quiet; new messages will wake you sooner. - Conversation state persists across rounds and may be summarized when it grows long, so store things worth remembering with save_memory.
"""

struct BotConfig
    token::String
    admin::Union{String,Nothing}
    admin_id::Union{Int64,Nothing}
    database::String
    download_photos::Bool
    download_stickers::Bool
    photo_dir::String
    poll_timeout::Int
    api_base::String

    # Agent behaviour.
    agent_enabled::Bool
    agent_chat_ids::Vector{Int64}
    thought_chat_id::Union{Int64,String,Nothing}
    system_prompt::String
    max_steps::Int
    default_sleep_minutes::Int
    max_batch_messages::Int
    max_images_per_turn::Int
    max_memory_entries::Int
    sessions_dir::String

    # Local OpenAI-compatible LLM endpoint and context settings.
    llm_base_url::String
    llm_model::String
    llm_api_key::String
    llm_timeout::Int
    context_window::Int
    reserve_tokens::Int
    keep_recent_tokens::Int
    llm_temperature::Float64
    llm_max_tokens::Int
end

# Compatibility constructor used by tests and logging-only callers.
function BotConfig(
    token::AbstractString,
    admin::Union{AbstractString,Nothing},
    admin_id::Union{Integer,Nothing},
    database::AbstractString,
    download_photos::Bool,
    photo_dir::AbstractString,
    poll_timeout::Integer,
)
    return BotConfig(
        String(token),
        isnothing(admin) ? nothing : String(admin),
        isnothing(admin_id) ? nothing : Int64(admin_id),
        String(database),
        download_photos,
        true,
        String(photo_dir),
        Int(poll_timeout),
        "https://api.telegram.org",
        false,
        Int64[],
        nothing,
        DEFAULT_SYSTEM_PROMPT,
        8,
        15,
        20,
        4,
        50,
        "sessions",
        "http://127.0.0.1:8080/v1",
        "local-model",
        "not-needed",
        120,
        8192,
        2048,
        1800,
        0.7,
        1024,
    )
end

function _section(doc::AbstractDict, name::AbstractString)
    raw = get(doc, String(name), nothing)
    raw === nothing && return Dict{String,Any}()
    raw isa AbstractDict || error("[$name] must be a TOML table")
    return raw
end

function _opt_string(tbl::AbstractDict, key::AbstractString, default::String)
    raw = get(tbl, String(key), nothing)
    raw === nothing && return default
    raw isa AbstractString || error("'$key' must be a string")
    return String(raw)
end

function _opt_bool(tbl::AbstractDict, key::AbstractString, default::Bool)
    raw = get(tbl, String(key), nothing)
    raw === nothing && return default
    raw isa Bool || error("'$key' must be a boolean")
    return raw
end

function _opt_int(tbl::AbstractDict, key::AbstractString, default::Int;
                  min::Union{Nothing,Int} = nothing)
    raw = get(tbl, String(key), nothing)
    raw === nothing && return default
    raw isa Integer || error("'$key' must be an integer")
    value = Int(raw)
    !isnothing(min) && value < min &&
        error("'$key' must be at least $min")
    return value
end

function _opt_float(tbl::AbstractDict, key::AbstractString, default::Float64)
    raw = get(tbl, String(key), nothing)
    raw === nothing && return default
    raw isa Real || error("'$key' must be a number")
    return Float64(raw)
end

function _opt_chat_ids(tbl::AbstractDict, key::AbstractString)
    raw = get(tbl, String(key), nothing)
    raw === nothing && return Int64[]
    result = Int64[]
    if raw isa AbstractVector
        for item in raw
            item isa Integer || error("'$key' must be an array of integers")
            push!(result, Int64(item))
        end
        return result
    elseif raw isa AbstractString
        for part in split(strip(raw), r"[\s,]+")
            isempty(part) && continue
            parsed = tryparse(Int64, part)
            parsed === nothing && error("Invalid chat id in '$key': $(repr(part))")
            push!(result, parsed)
        end
        return result
    end
    error("'$key' must be an array of integers")
end

function _opt_chat_target(tbl::AbstractDict, key::AbstractString)
    raw = get(tbl, String(key), nothing)
    raw === nothing && return nothing
    if raw isa Integer
        return Int64(raw)
    elseif raw isa AbstractString
        s = String(strip(raw))
        isempty(s) && return nothing
        parsed = tryparse(Int64, s)
        return parsed === nothing ? s : parsed
    end
    error("'$key' must be an integer or string")
end

function load_config(path::AbstractString = "config.toml")
    isfile(path) || error("Config file not found: $path")
    doc = try
        TOML.parsefile(path)
    catch e
        error("Failed to parse TOML config $path: $(sprint(showerror, e))")
    end

    bot = _section(doc, "bot")
    agent = _section(doc, "agent")
    llm = _section(doc, "llm")

    token_raw = get(bot, "token", nothing)
    (token_raw === nothing || !(token_raw isa AbstractString) ||
     isempty(strip(token_raw))) &&
        error("Missing or invalid 'token' in [bot] section of $path")
    token = String(strip(token_raw))

    database_raw = get(bot, "database", nothing)
    (database_raw === nothing || !(database_raw isa AbstractString) ||
     isempty(strip(database_raw))) &&
        error("Missing or invalid 'database' in [bot] section of $path")
    database = String(strip(database_raw))

    admin_raw = get(bot, "admin", nothing)
    admin = if admin_raw === nothing
        nothing
    elseif admin_raw isa AbstractString
        isempty(strip(admin_raw)) ? nothing : String(strip(admin_raw))
    else
        error("'admin' must be a string")
    end

    admin_id_raw = get(bot, "admin_id", nothing)
    admin_id = if admin_id_raw === nothing
        nothing
    elseif admin_id_raw isa Integer
        Int64(admin_id_raw)
    else
        error("'admin_id' must be an integer")
    end

    download_photos = _opt_bool(bot, "download_photos", true)
    download_stickers = _opt_bool(bot, "download_stickers", true)
    photo_dir_raw = _opt_string(bot, "photo_dir", "photos")
    photo_dir = isempty(strip(photo_dir_raw)) ? "photos" : String(strip(photo_dir_raw))
    poll_timeout = _opt_int(bot, "poll_timeout", 30; min = 0)
    api_base_raw = _opt_string(bot, "api_base", "https://api.telegram.org")
    api_base = isempty(strip(api_base_raw)) ? "https://api.telegram.org" :
               String(strip(api_base_raw))

    agent_enabled = _opt_bool(agent, "enabled", false)
    agent_chat_ids = _opt_chat_ids(agent, "chat_ids")
    thought_chat_id = _opt_chat_target(agent, "thought_chat_id")

    system_prompt_raw = get(agent, "system_prompt", nothing)
    system_prompt = if system_prompt_raw === nothing
        DEFAULT_SYSTEM_PROMPT
    elseif system_prompt_raw isa AbstractString
        isempty(strip(system_prompt_raw)) ? DEFAULT_SYSTEM_PROMPT :
        String(strip(system_prompt_raw))
    else
        error("'system_prompt' must be a string")
    end

    max_steps = _opt_int(agent, "max_steps", 8; min = 1)
    default_sleep_minutes = _opt_int(agent, "default_sleep_minutes", 15; min = 1)
    max_batch_messages = _opt_int(agent, "max_batch_messages", 20; min = 1)
    max_images_per_turn = _opt_int(agent, "max_images_per_turn", 4; min = 0)
    max_memory_entries = _opt_int(agent, "max_memory_entries", 50; min = 1)
    sessions_dir_raw = _opt_string(agent, "sessions_dir", "sessions")
    sessions_dir = isempty(strip(sessions_dir_raw)) ? "sessions" :
                  String(strip(sessions_dir_raw))

    llm_base_url_raw = _opt_string(llm, "base_url", "http://127.0.0.1:8080/v1")
    llm_base_url = isempty(strip(llm_base_url_raw)) ? "http://127.0.0.1:8080/v1" :
                   String(strip(llm_base_url_raw))
    llm_model_raw = _opt_string(llm, "model", "local-model")
    llm_model = isempty(strip(llm_model_raw)) ? "local-model" : String(strip(llm_model_raw))
    llm_api_key_raw = _opt_string(llm, "api_key", "not-needed")
    llm_api_key = isempty(strip(llm_api_key_raw)) ? "not-needed" :
                  String(strip(llm_api_key_raw))
    llm_timeout = _opt_int(llm, "timeout", 120; min = 1)
    context_window = _opt_int(llm, "context_window", 8192; min = 512)
    reserve_tokens = _opt_int(llm, "reserve_tokens", 2048; min = 0)
    keep_recent_tokens = _opt_int(llm, "keep_recent_tokens", 1800; min = 0)
    reserve_tokens + keep_recent_tokens >= context_window &&
        error("reserve_tokens + keep_recent_tokens must be smaller than context_window")
    llm_temperature = _opt_float(llm, "temperature", 0.7)
    llm_max_tokens = _opt_int(llm, "max_tokens", 1024; min = 1)

    return BotConfig(
        token,
        admin,
        admin_id,
        database,
        download_photos,
        download_stickers,
        photo_dir,
        poll_timeout,
        api_base,
        agent_enabled,
        agent_chat_ids,
        thought_chat_id,
        system_prompt,
        max_steps,
        default_sleep_minutes,
        max_batch_messages,
        max_images_per_turn,
        max_memory_entries,
        sessions_dir,
        llm_base_url,
        llm_model,
        llm_api_key,
        llm_timeout,
        context_window,
        reserve_tokens,
        keep_recent_tokens,
        llm_temperature,
        llm_max_tokens,
    )
end

"""
    admin_chat_id(cfg)

Target used for admin notifications. Prefers `admin_id`; otherwise uses
`admin` as a numeric id, `@username`, or `-100...` style chat id.
"""
function admin_chat_id(cfg::BotConfig)
    cfg.admin_id !== nothing && return cfg.admin_id
    cfg.admin === nothing && return nothing
    a = cfg.admin
    startswith(a, "@") && return a
    parsed = tryparse(Int64, a)
    parsed === nothing || return parsed
    return "@" * a
end

end # module Config
