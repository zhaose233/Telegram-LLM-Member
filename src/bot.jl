module Bot

using Dates
using SQLite
using ImageMagick

using TgLogBot.Utils: best_photo, truncate_text, jget
using TgLogBot.Config: BotConfig, load_config, admin_chat_id
using TgLogBot.Database:
    DatabaseMessage, initialize_db, insert_message, to_database_message,
    fetch_messages_after, max_message_id
using TgLogBot.Telegram:
    TelegramClient, TelegramAPIError, get_updates, get_file_path,
    download_file, send_message, extract_update_message
using TgLogBot.Sessions: SessionStore
using TgLogBot.LLM: LLMClient
using TgLogBot.Agent:
    AgentContext, AgentState, AgentStateStore, get_state, note_incoming!,
    drain_wake!, run_agent_turn, restore_agent_state!, format_message_batch,
    build_timer_prompt, collect_image_paths

export download_message_photo, download_message_sticker, process_update, run_bot, main

mutable struct BotRuntime
    cfg::BotConfig
    db::SQLite.DB
    client::TelegramClient
    llm::Union{LLMClient,Nothing}
    sessions::SessionStore
    states::AgentStateStore
    workers::Dict{Int,Task}
    lock::ReentrantLock
    stop::Ref{Bool}
end

function BotRuntime(cfg::BotConfig, db::SQLite.DB, client::TelegramClient)
    llm = if cfg.agent_enabled
        LLMClient(;
            base_url = cfg.llm_base_url,
            model = cfg.llm_model,
            api_key = cfg.llm_api_key,
            timeout = cfg.llm_timeout,
            temperature = cfg.llm_temperature,
            max_tokens = cfg.llm_max_tokens,
        )
    else
        nothing
    end
    return BotRuntime(
        cfg,
        db,
        client,
        llm,
        SessionStore(cfg.sessions_dir),
        AgentStateStore(),
        Dict{Int,Task}(),
        ReentrantLock(),
        Ref(false),
    )
end

function notify_admin(client::TelegramClient, cfg::BotConfig, text::AbstractString)
    chat = admin_chat_id(cfg)
    chat === nothing && return
    try
        send_message(client, chat, truncate_text(text))
    catch e
        e isa InterruptException && rethrow()
        println("Failed to send admin notification: ", sprint(showerror, e))
    end
    return
end

"""
    download_message_photo(client, cfg, msg)

Download the largest photo of `msg` into
`<photo_dir>/<chat_id>/<YYYYMMDD_HHMMSS>_<msgId>_<file_unique_id>.<ext>`.
Returns the saved path, or `nothing` when the message has no photo or the
file already exists.
"""
function download_message_photo(client::TelegramClient, cfg::BotConfig, msg)
    photo = best_photo(msg)
    photo === nothing && return nothing

    file_id_raw = jget(photo, :file_id)
    (file_id_raw === nothing || file_id_raw === missing) && return nothing
    file_id = String(file_id_raw)
    isempty(file_id) && return nothing

    file_path = get_file_path(client, file_id)

    msgid = Int64(msg[:message_id])
    chatid = Int64(msg[:chat][:id])
    date_seconds = Int64(msg[:date])
    stamp = Dates.format(Dates.unix2datetime(date_seconds), "yyyymmdd_HHMMSS")

    ext = splitext(file_path)[2]
    isempty(ext) && (ext = ".jpg")

    unique_id_raw = jget(photo, :file_unique_id)
    base = (unique_id_raw === nothing || unique_id_raw === missing) ?
        basename(file_path) : String(unique_id_raw)
    safe = replace(base, r"[^A-Za-z0-9_.-]" => "_")
    if !endswith(lowercase(safe), lowercase(ext))
        safe *= ext
    end

    dest = joinpath(cfg.photo_dir, string(chatid), "$(stamp)_$(msgid)_$(safe)")
    if isfile(dest)
        println("Photo already downloaded: ", dest)
        return nothing
    end

    download_file(client, file_path, dest)
    println("Downloaded photo: ", dest)
    return dest
end

function _convert_webp_to_png(src::AbstractString, dest::AbstractString)
    wand = ImageMagick.MagickWand()
    ImageMagick.readimage(wand, String(src))
    ImageMagick.resetiterator(wand)
    blob = ImageMagick.getblob(wand, "PNG")
    mkpath(dirname(dest))
    write(dest, blob)
    return dest
end

"""
    download_message_sticker(client, cfg, msg)

Download a static sticker (animated/video stickers are skipped) into
`<photo_dir>/<chat_id>/<YYYYMMDD_HHMMSS>_<msgId>_sticker_<file_unique_id>.<ext>`.
WebP stickers are converted to PNG so vision models can read them. Returns the
saved path, or `nothing` when the message has no static sticker or it already
exists.
"""
function download_message_sticker(client::TelegramClient, cfg::BotConfig, msg)
    sticker = jget(msg, :sticker)
    (sticker === nothing || sticker === missing) && return nothing
    jget(sticker, :is_animated, false) === true && return nothing
    jget(sticker, :is_video, false) === true && return nothing

    file_id_raw = jget(sticker, :file_id)
    (file_id_raw === nothing || file_id_raw === missing) && return nothing
    file_id = String(file_id_raw)
    isempty(file_id) && return nothing

    file_path = get_file_path(client, file_id)

    msgid = Int64(msg[:message_id])
    chatid = Int64(msg[:chat][:id])
    date_seconds = Int64(msg[:date])
    stamp = Dates.format(Dates.unix2datetime(date_seconds), "yyyymmdd_HHMMSS")

    ext = lowercase(splitext(file_path)[2])
    isempty(ext) && (ext = ".webp")

    unique_id_raw = jget(sticker, :file_unique_id)
    base = (unique_id_raw === nothing || unique_id_raw === missing) ?
        basename(file_path) : String(unique_id_raw)
    safe = replace(base, r"[^A-Za-z0-9_.-]" => "_")
    stem = splitext(safe)[1]
    isempty(stem) && (stem = "sticker")

    dir = joinpath(cfg.photo_dir, string(chatid))
    if ext == ".webp"
        final_dest = joinpath(dir, "$(stamp)_$(msgid)_sticker_$(stem).png")
        if isfile(final_dest)
            println("Sticker already downloaded: ", final_dest)
            return nothing
        end
        raw_dest = joinpath(dir, "$(stamp)_$(msgid)_sticker_$(stem).webp")
        try
            if !isfile(raw_dest)
                download_file(client, file_path, raw_dest)
            end
            _convert_webp_to_png(raw_dest, final_dest)
            rm(raw_dest; force = true)
            println("Downloaded sticker: ", final_dest)
            return final_dest
        catch e
            e isa InterruptException && rethrow()
            println("Error converting sticker (keeping raw WebP): ", sprint(showerror, e))
            return isfile(raw_dest) ? raw_dest : nothing
        end
    else
        dest = joinpath(dir, "$(stamp)_$(msgid)_sticker_$(stem)$(ext)")
        if isfile(dest)
            println("Sticker already downloaded: ", dest)
            return nothing
        end
        download_file(client, file_path, dest)
        println("Downloaded sticker: ", dest)
        return dest
    end
end

function handle_message(db, client::TelegramClient, cfg::BotConfig, msg)
    dm = try
        to_database_message(msg)
    catch e
        e isa InterruptException && rethrow()
        err = "Error parsing message: " * sprint(showerror, e)
        println(err)
        notify_admin(client, cfg, err)
        return false
    end

    println(dm)
    try
        insert_message(db, dm)
        println("Inserted.")
    catch e
        e isa InterruptException && rethrow()
        err = "Error inserting message into database: " * sprint(showerror, e)
        println(err)
        notify_admin(client, cfg, err)
        return false
    end

    if cfg.download_photos
        try
            download_message_photo(client, cfg, msg)
        catch e
            e isa InterruptException && rethrow()
            println("Error downloading photo: ", sprint(showerror, e))
        end
    end

    if cfg.download_stickers
        try
            download_message_sticker(client, cfg, msg)
        catch e
            e isa InterruptException && rethrow()
            println("Error downloading sticker: ", sprint(showerror, e))
        end
    end
    return true
end

function _message_chat_id(msg)
    try
        return Int64(msg[:chat][:id])
    catch
        return nothing
    end
end

function _message_chat_type(msg)
    try
        return String(msg[:chat][:type])
    catch
        return nothing
    end
end

function agent_handles_chat(cfg::BotConfig, chat_id::Int, chat_type::Union{String,Nothing})
    cfg.agent_enabled || return false
    if !isempty(cfg.agent_chat_ids)
        return chat_id in cfg.agent_chat_ids
    end
    # With no explicit chat list, act only in groups/supergroups.
    chat_type === nothing && return true
    return chat_type in ("group", "supergroup")
end

function agent_context(runtime::BotRuntime)
    runtime.llm === nothing && error("Agent is disabled")
    return AgentContext(
        runtime.cfg,
        runtime.db,
        runtime.client,
        runtime.llm,
        runtime.sessions,
        runtime.states,
    )
end

function ensure_worker!(runtime::BotRuntime, chat_id::Int)
    lock(runtime.lock) do
        if !haskey(runtime.workers, chat_id)
            state = get_state(runtime.states, chat_id)
            ctx = agent_context(runtime)
            # Restore cursor/baseline synchronously before the first message is logged.
            restore_agent_state!(ctx, chat_id, state)
            runtime.workers[chat_id] = @async agent_worker_loop(runtime, chat_id)
        end
    end
    return runtime
end

function prepare_agent_message!(runtime::BotRuntime, msg)
    runtime.cfg.agent_enabled || return
    chat_id = _message_chat_id(msg)
    chat_id === nothing && return
    agent_handles_chat(runtime.cfg, chat_id, _message_chat_type(msg)) || return
    ensure_worker!(runtime, chat_id)
    return
end

function notify_agent_message!(runtime::BotRuntime, msg)
    runtime.cfg.agent_enabled || return
    chat_id = _message_chat_id(msg)
    chat_id === nothing && return
    agent_handles_chat(runtime.cfg, chat_id, _message_chat_type(msg)) || return
    state = get_state(runtime.states, chat_id)
    # Bump epoch after the message has been inserted so a pending reply can
    # detect it and restart with the fresh batch.
    note_incoming!(state)
    return
end

function wait_for_agent_wake(runtime::BotRuntime, state::AgentState, deadline::Float64)
    while !runtime.stop[]
        if isready(state.wake_ch)
            try
                take!(state.wake_ch)
            catch
            end
            return :woken
        end
        if time() >= deadline
            return :timer
        end
        nap = deadline == Inf ? 0.5 : clamp(deadline - time(), 0.01, 0.5)
        sleep(nap)
    end
    return :stop
end

function agent_worker_loop(runtime::BotRuntime, chat_id::Int)
    ctx = agent_context(runtime)
    state = get_state(runtime.states, chat_id)
    deadline = Inf

    while !runtime.stop[]
        try
            unread = fetch_messages_after(
                ctx.db,
                chat_id,
                state.last_seen_msg_id;
                limit = ctx.cfg.max_batch_messages,
            )

            if isempty(unread)
                wake_reason = wait_for_agent_wake(runtime, state, deadline)
                wake_reason === :stop && break
                unread = fetch_messages_after(
                    ctx.db,
                    chat_id,
                    state.last_seen_msg_id;
                    limit = ctx.cfg.max_batch_messages,
                )
                if isempty(unread)
                    if wake_reason === :timer
                        prompt = build_timer_prompt(chat_id, state)
                        result = run_agent_turn(
                            ctx,
                            chat_id,
                            ctx.cfg.system_prompt,
                            prompt,
                        )
                        if !result.interrupted
                            deadline = time() + result.sleep_minutes * 60
                        end
                    end
                    continue
                end
            end

            drain_wake!(state)
            last_seen = Int(unread[end].msgId)
            lock(state.lock) do
                state.last_seen_msg_id = last_seen
            end

            prompt = format_message_batch(chat_id, unread)
            images = collect_image_paths(ctx.cfg, chat_id, unread)
            result = run_agent_turn(
                ctx,
                chat_id,
                ctx.cfg.system_prompt,
                prompt;
                images = images,
            )

            if result.interrupted
                # Newer messages arrived while replying; immediately start a
                # fresh loop with the new batch instead of sleeping.
                continue
            end
            deadline = time() + result.sleep_minutes * 60
        catch e
            e isa InterruptException && break
            err = "Agent worker error for chat $(chat_id): " * sprint(showerror, e)
            println(err)
            notify_admin(runtime.client, runtime.cfg, err)
            # Back off briefly so a broken endpoint does not spin tightly.
            deadline = time() + 60
            sleep(1)
        end
    end
    return
end

function process_update(db, client::TelegramClient, cfg::BotConfig, update;
                        runtime::Union{BotRuntime,Nothing} = nothing)
    msg = extract_update_message(update)
    msg === nothing && return
    try
        if runtime !== nothing
            prepare_agent_message!(runtime, msg)
        end
        inserted = handle_message(db, client, cfg, msg)
        if inserted && runtime !== nothing
            notify_agent_message!(runtime, msg)
        end
    catch e
        e isa InterruptException && rethrow()
        err = "Error handling message: " * sprint(showerror, e)
        println(err)
        notify_admin(client, cfg, err)
    end
    return
end

"""
    run_bot(config_path = "config.toml")

Load config, initialize the SQLite database, start agent workers if enabled,
and run the long-polling loop.
"""
function run_bot(config_path::AbstractString = "config.toml")
    println("LOG BOT STARTING...")
    cfg = load_config(config_path)
    runtime::Union{BotRuntime,Nothing} = nothing

    db = SQLite.DB(cfg.database)
    try
        initialize_db(db)
        client = TelegramClient(cfg.token, cfg.api_base)
        (cfg.download_photos || cfg.download_stickers) && mkpath(cfg.photo_dir)
        admin = admin_chat_id(cfg)
        println("Admin notification target: ", admin === nothing ? "<none>" : admin)

        runtime = BotRuntime(cfg, db, client)
        if cfg.agent_enabled
            mkpath(cfg.sessions_dir)
            println(
                "Agent enabled | LLM: $(cfg.llm_base_url) model=$(cfg.llm_model) | sessions: $(cfg.sessions_dir)",
            )
            for chat_id in cfg.agent_chat_ids
                ensure_worker!(runtime, chat_id)
            end
        else
            println("Agent disabled (logging only).")
        end

        offset = Int64(0)
        while true
            try
                updates = get_updates(client, offset; timeout_sec = cfg.poll_timeout)
                for upd in updates
                    update_id = Int64(upd[:update_id])
                    process_update(db, client, cfg, upd; runtime = runtime)
                    offset = update_id + 1
                end
            catch e
                e isa InterruptException && rethrow()
                println("Polling error: ", sprint(showerror, e))
                sleep(5)
            end
        end
    catch e
        e isa InterruptException || rethrow()
        println("\nBot stopped.")
    finally
        if runtime !== nothing
            runtime.stop[] = true
        end
        close(db)
    end
    return
end

function main(args::AbstractVector{<:AbstractString} = ARGS)
    if !isempty(args) && args[1] in ("-h", "--help")
        println("Usage: julia --project=. tg-log-bot.jl [config.toml]")
        return
    end
    config_path = isempty(args) ? "config.toml" : String(args[1])
    run_bot(config_path)
    return
end

end # module Bot
