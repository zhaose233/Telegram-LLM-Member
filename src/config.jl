module Config

export BotConfig, load_config, admin_chat_id, DEFAULT_SYSTEM_PROMPT

const DEFAULT_SYSTEM_PROMPT = """
You are a long-lived member of this Telegram group chat. Read the new messages carefully, use your notes and chat history tools when useful, and only speak when you have something genuinely helpful, relevant, or funny to add. Keep replies short and conversational. Use reply_message with the matching message id when replying, or react_emoji for a lightweight reaction. By default reply_message will refuse to send if newer messages arrived while you were thinking, and the bot will immediately start a new turn with those messages; use send_right_now = true only when the reply is still valid and urgent despite newer messages. When you are done with the current round, call finish_and_sleep with the number of minutes to wait if the chat stays quiet.
"""

struct BotConfig
    token::String
    admin::Union{String,Nothing}
    admin_id::Union{Int64,Nothing}
    database::String
    download_photos::Bool
    photo_dir::String
    poll_timeout::Int
    api_base::String

    # Agent behaviour.
    agent_enabled::Bool
    agent_chat_ids::Vector{Int64}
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

# Compatibility constructor used by existing tests and logging-only callers.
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
        String(photo_dir),
        Int(poll_timeout),
        "https://api.telegram.org",
        false,
        Int64[],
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

"""
    parse_ini(text)

Parse a simple INI document. Section and key names are lower-cased. Indented
continuation lines are appended to the previous key with newlines, which lets
long prompt strings remain readable in `config.ini`.
"""
function parse_ini(text::AbstractString)
    sections = Dict{String,Dict{String,String}}()
    current = ""
    last_key = nothing

    for raw in split(replace(text, "\r\n" => "\n"), '\n')
        line = replace(raw, '\r' => "")
        stripped = strip(line)
        isempty(stripped) && continue
        (startswith(stripped, ';') || startswith(stripped, '#')) && continue

        if startswith(stripped, '[') && endswith(stripped, ']')
            current = lowercase(strip(stripped[2:prevind(stripped, lastindex(stripped))]))
            get!(sections, current, Dict{String,String}())
            last_key = nothing
            continue
        end

        if !isempty(line) && (line[1] == ' ' || line[1] == '\t') &&
           last_key !== nothing && haskey(get!(sections, current, Dict{String,String}()), last_key)
            sec = get!(sections, current, Dict{String,String}())
            sec[last_key] = sec[last_key] * "\n" * String(stripped)
            continue
        end

        if occursin('=', stripped)
            idx = findfirst('=', stripped)
            key = lowercase(strip(stripped[1:prevind(stripped, idx)]))
            val = strip(stripped[nextind(stripped, idx):end])
            if length(val) >= 2 &&
               ((val[1] == '"' && val[lastindex(val)] == '"') ||
                (val[1] == '\'' && val[lastindex(val)] == '\''))
                val = val[nextind(val, firstindex(val)):prevind(val, lastindex(val))]
            end
            sec = get!(sections, current, Dict{String,String}())
            sec[key] = String(val)
            last_key = key
        end
    end

    return sections
end

function parse_ini_bool(value::AbstractString, default::Bool)
    v = lowercase(strip(value))
    isempty(v) && return default
    v in ("1", "true", "yes", "on") && return true
    v in ("0", "false", "no", "off") && return false
    error("Invalid boolean value in config: $(repr(value))")
end

function parse_int_value(value::AbstractString, name::AbstractString;
                         default::Union{Nothing,Int} = nothing,
                         min::Union{Nothing,Int} = nothing)
    s = strip(value)
    isempty(s) && !isnothing(default) && return default
    parsed = tryparse(Int, s)
    parsed === nothing && error("'$name' must be an integer: $(repr(value))")
    !isnothing(min) && parsed < min &&
        error("'$name' must be at least $min: $(repr(value))")
    return parsed
end

function parse_float_value(value::AbstractString, name::AbstractString;
                           default::Union{Nothing,Float64} = nothing)
    s = strip(value)
    isempty(s) && !isnothing(default) && return default
    parsed = tryparse(Float64, s)
    parsed === nothing && error("'$name' must be a number: $(repr(value))")
    return parsed
end

function parse_chat_ids(value::AbstractString)
    result = Int64[]
    for part in split(strip(value), r"[\s,]+")
        isempty(part) && continue
        parsed = tryparse(Int64, part)
        parsed === nothing && error("Invalid chat id in 'ChatIds': $(repr(part))")
        push!(result, parsed)
    end
    return result
end

function load_config(path::AbstractString = "config.ini")
    isfile(path) || error("Config file not found: $path")
    sections = parse_ini(read(path, String))

    bot = get(sections, "bot", nothing)
    bot === nothing && error("Missing [Bot] section in config file: $path")

    token = get(bot, "token", nothing)
    (token === nothing || isempty(strip(token))) &&
        error("Missing 'Token' in [Bot] section of $path")

    database = get(bot, "database", nothing)
    (database === nothing || isempty(strip(database))) &&
        error("Missing 'Database' in [Bot] section of $path")

    admin_raw = get(bot, "admin", nothing)
    admin = if admin_raw === nothing || isempty(strip(admin_raw))
        nothing
    else
        String(strip(admin_raw))
    end

    admin_id = nothing
    admin_id_raw = get(bot, "adminid", nothing)
    if admin_id_raw !== nothing && !isempty(strip(admin_id_raw))
        parsed = tryparse(Int64, strip(admin_id_raw))
        parsed === nothing && error("'AdminId' must be an integer: $(repr(admin_id_raw))")
        admin_id = parsed
    end

    download_photos = if haskey(bot, "downloadphotos")
        parse_ini_bool(bot["downloadphotos"], true)
    else
        true
    end

    photo_dir_raw = get(bot, "photodir", "photos")
    photo_dir = isempty(strip(photo_dir_raw)) ? "photos" : String(strip(photo_dir_raw))

    poll_timeout_raw = get(bot, "polltimeout", "30")
    poll_timeout = parse_int_value(poll_timeout_raw, "PollTimeout"; min = 0)

    api_base_raw = get(bot, "apibase", "https://api.telegram.org")
    api_base = isempty(strip(api_base_raw)) ? "https://api.telegram.org" :
               String(strip(api_base_raw))

    agent = get(sections, "agent", Dict{String,String}())
    llm = get(sections, "llm", Dict{String,String}())

    agent_enabled = if haskey(agent, "enabled")
        parse_ini_bool(agent["enabled"], false)
    else
        false
    end

    agent_chat_ids = if haskey(agent, "chatids")
        parse_chat_ids(agent["chatids"])
    else
        Int64[]
    end

    system_prompt_raw = get(agent, "systemprompt", nothing)
    system_prompt = if system_prompt_raw === nothing || isempty(strip(system_prompt_raw))
        DEFAULT_SYSTEM_PROMPT
    else
        replace(strip(system_prompt_raw), "\\n" => "\n")
    end

    max_steps = parse_int_value(get(agent, "maxsteps", "8"), "MaxSteps"; min = 1)
    default_sleep_minutes = parse_int_value(
        get(agent, "defaultsleepminutes", "15"),
        "DefaultSleepMinutes";
        min = 1,
    )
    max_batch_messages = parse_int_value(
        get(agent, "maxbatchmessages", "20"),
        "MaxBatchMessages";
        min = 1,
    )
    max_images_per_turn = parse_int_value(
        get(agent, "maximagesperturn", "4"),
        "MaxImagesPerTurn";
        min = 0,
    )
    sessions_dir_raw = get(agent, "sessionsdir", "sessions")
    sessions_dir = isempty(strip(sessions_dir_raw)) ? "sessions" : String(strip(sessions_dir_raw))

    llm_base_url_raw = get(llm, "baseurl", "http://127.0.0.1:8080/v1")
    llm_base_url = isempty(strip(llm_base_url_raw)) ? "http://127.0.0.1:8080/v1" :
                   String(strip(llm_base_url_raw))
    llm_model_raw = get(llm, "model", "local-model")
    llm_model = isempty(strip(llm_model_raw)) ? "local-model" : String(strip(llm_model_raw))
    llm_api_key_raw = get(llm, "apikey", "not-needed")
    llm_api_key = isempty(strip(llm_api_key_raw)) ? "not-needed" : String(strip(llm_api_key_raw))
    llm_timeout = parse_int_value(get(llm, "timeout", "120"), "Timeout"; min = 1)
    context_window = parse_int_value(get(llm, "contextwindow", "8192"), "ContextWindow"; min = 512)
    reserve_tokens = parse_int_value(get(llm, "reservetokens", "2048"), "ReserveTokens"; min = 0)
    keep_recent_tokens = parse_int_value(
        get(llm, "keeprecenttokens", "1800"),
        "KeepRecentTokens";
        min = 0,
    )
    reserve_tokens + keep_recent_tokens >= context_window &&
        error("ReserveTokens + KeepRecentTokens must be smaller than ContextWindow")
    llm_temperature = parse_float_value(get(llm, "temperature", "0.7"), "Temperature")
    llm_max_tokens = parse_int_value(get(llm, "maxtokens", "1024"), "MaxTokens"; min = 1)

    return BotConfig(
        String(strip(token)),
        admin,
        admin_id,
        String(strip(database)),
        download_photos,
        photo_dir,
        poll_timeout,
        api_base,
        agent_enabled,
        agent_chat_ids,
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

Target used for admin notifications. Prefers `AdminId`; otherwise uses `Admin`
as a numeric id, `@username`, or `-100...` style chat id.
"""
function admin_chat_id(cfg::BotConfig)
    cfg.admin_id !== nothing && return cfg.admin_id
    cfg.admin === nothing && return nothing
    a = cfg.admin
    startswith(a, "@") && return a
    parsed = tryparse(Int64, a)
    parsed !== nothing && return parsed
    return "@" * a
end

end # module Config
