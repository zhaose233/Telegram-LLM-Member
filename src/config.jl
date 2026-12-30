module Config

using TOML

export BotConfig, load_config, admin_chat_id, DEFAULT_SYSTEM_PROMPT

const DEFAULT_SYSTEM_PROMPT = """
You are a long-lived member of this Telegram group chat. Read the new messages carefully, use your notes and chat history tools when useful, and only speak when you have something genuinely helpful, relevant, or funny to add. Keep replies short and conversational. Use reply_message with the matching message id when replying, react_emoji for a lightweight reaction, send_sticker to send a sticker, or send_thought to post a short musing to the configured thought channel. By default reply_message will refuse to send if newer messages arrived while you were thinking, and the bot will immediately start a new turn with those messages; use send_right_now = true only when the reply is still valid and urgent despite newer messages. When you are done with the current round, call finish_and_sleep with the number of minutes to wait if the chat stays quiet.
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
