module Telegram

using HTTP
using JSON3

using TgLogBot.Utils: jget

export TelegramAPIError, TelegramClient, api_call, get_updates,
       get_file_path, download_file, send_message, send_sticker,
       react_message_emoji, extract_update_message

const DEFAULT_API_BASE = "https://api.telegram.org"

struct TelegramAPIError <: Exception
    code::Int
    description::String
end

Base.showerror(io::IO, e::TelegramAPIError) =
    print(io, "Telegram API error $(e.code): $(e.description)")

struct TelegramClient
    token::String
    base_url::String
end

"""
    TelegramClient(token; base_url=DEFAULT_API_BASE)

Create a Telegram Bot API client. The API base URL is configured in
`config.toml` (`[bot] api_base`).
"""
function TelegramClient(token::AbstractString)
    return TelegramClient(String(token), DEFAULT_API_BASE)
end

function api_call(client::TelegramClient, method::AbstractString;
                  payload = nothing, timeout::Real = 60)
    url = "$(client.base_url)/bot$(client.token)/$(method)"
    body = payload === nothing ? "{}" : JSON3.write(payload)
    headers = ["Content-Type" => "application/json"]

    resp = HTTP.post(
        url,
        headers,
        body;
        status_exception = false,
        connect_timeout = 15,
        request_timeout = timeout,
        read_idle_timeout = timeout,
    )

    raw = String(resp.body)
    data = try
        JSON3.read(raw)
    catch
        nothing
    end

    ok = data !== nothing && haskey(data, :ok) && data[:ok] === true
    if !ok
        code = data !== nothing && haskey(data, :error_code) ? Int(data[:error_code]) : Int(resp.status)
        desc = data !== nothing && haskey(data, :description) ? String(data[:description]) : "HTTP $(resp.status): $raw"
        throw(TelegramAPIError(code, desc))
    end

    return get(data, :result, nothing)
end

function get_updates(client::TelegramClient, offset::Integer; timeout_sec::Integer = 30)
    payload = Dict{String,Any}("timeout" => Int(timeout_sec))
    offset > 0 && (payload["offset"] = Int(offset))
    result = api_call(client, "getUpdates";
                      payload = payload,
                      timeout = timeout_sec + 25)
    return result === nothing ? Any[] : result
end

function get_file_path(client::TelegramClient, file_id::AbstractString)
    result = api_call(client, "getFile";
                      payload = Dict{String,Any}("file_id" => String(file_id)))
    result === nothing && throw(TelegramAPIError(0, "getFile returned no result"))
    file_path = jget(result, :file_path)
    (file_path === nothing || isempty(String(file_path))) &&
        throw(TelegramAPIError(0, "getFile returned no file_path"))
    return String(file_path)
end

function download_file(client::TelegramClient, file_path::AbstractString,
                       dest::AbstractString)
    url = "$(client.base_url)/file/bot$(client.token)/$(file_path)"
    mkpath(dirname(dest))
    tmp = dest * ".part"

    try
        open(tmp, "w") do io
            resp = HTTP.request(
                "GET",
                url;
                response_stream = io,
                status_exception = false,
                connect_timeout = 15,
                request_timeout = 300,
                read_idle_timeout = 120,
            )
            if resp.status != 200
                throw(TelegramAPIError(Int(resp.status),
                                       "Failed to download file (HTTP $(resp.status))"))
            end
        end
        mv(tmp, dest; force = true)
    catch
        isfile(tmp) && rm(tmp; force = true)
        rethrow()
    end

    return dest
end

"""
    send_message(client, chat_id, text; reply_to_message_id=0)

Send a Telegram text message, optionally as a reply to another message.
"""
function send_message(client::TelegramClient, chat_id, text::AbstractString;
                      reply_to_message_id::Integer = 0)
    payload = Dict{String,Any}(
        "chat_id" => chat_id,
        "text" => String(text),
    )
    if reply_to_message_id > 0
        payload["reply_parameters"] = Dict("message_id" => Int(reply_to_message_id))
    end
    return api_call(client, "sendMessage"; payload = payload, timeout = 60)
end

"""
    send_sticker(client, chat_id, sticker; reply_to_message_id=0)

Send a sticker by Telegram `file_id` (or any sticker reference accepted by
`sendSticker`), optionally as a reply to another message.
"""
function send_sticker(client::TelegramClient, chat_id, sticker::AbstractString;
                      reply_to_message_id::Integer = 0)
    payload = Dict{String,Any}(
        "chat_id" => chat_id,
        "sticker" => String(sticker),
    )
    if reply_to_message_id > 0
        payload["reply_parameters"] = Dict("message_id" => Int(reply_to_message_id))
    end
    return api_call(client, "sendSticker"; payload = payload, timeout = 60)
end

"""
    react_message_emoji(client, chat_id, msg_id, emoji)

Set an emoji reaction on a Telegram message.
"""
function react_message_emoji(client::TelegramClient, chat_id::Integer,
                             msg_id::Integer, emoji::AbstractString)
    payload = Dict{String,Any}(
        "chat_id" => Int64(chat_id),
        "message_id" => Int64(msg_id),
        "reaction" => [Dict("type" => "emoji", "emoji" => String(emoji))],
    )
    return api_call(client, "setMessageReaction"; payload = payload, timeout = 30)
end

"""
    extract_update_message(update)

Return the `Message` carried by an update, if any.
"""
function extract_update_message(update)
    for key in (:message, :edited_message, :channel_post, :edited_channel_post)
        m = jget(update, key)
        (m !== nothing && m !== missing) && return m
    end
    return nothing
end

end # module Telegram
