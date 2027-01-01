module Database

using Dates
using JSON3
using DBInterface
using SQLite

using TgLogBot.Utils: jget, as_string, as_int, best_photo

export DatabaseMessage, MemoryEntry, initialize_db, insert_message,
       to_database_message, list_memories, save_memory_entry,
       delete_memory_entry, count_memories, search_history,
       fetch_messages_after, fetch_messages_around, max_message_id,
       message_sticker_id, message_media_unique_id

struct MemoryEntry
    topic::String
    content::String
    updated_at::String
end

struct DatabaseMessage
    msgId::Int64
    Time::String
    ChatId::Int64
    Username::Union{String,Missing}
    UserId::Union{Int64,Missing}
    UserFirstName::Union{String,Missing}
    SenderChatId::Union{Int64,Missing}
    SenderChatUsername::Union{String,Missing}
    SenderChatFirstName::Union{String,Missing}
    ReplyId::Union{Int64,Missing}
    Quote::Union{String,Missing}
    ViaBot::Union{String,Missing}
    content::Union{String,Missing}
    StickerId::Union{String,Missing}
    StickerEmoji::Union{String,Missing}
    Photo::Union{String,Missing}
    Video::Union{String,Missing}
    Others::String
end

const CREATE_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    msgId INTEGER NOT NULL,
    Time DATETIME NOT NULL,
    ChatId INTEGER NOT NULL,
    Username TEXT,
    UserId INTEGER,
    UserFirstName TEXT,
    SenderChatId INTEGER,
    SenderChatUsername TEXT,
    SenderChatFirstName TEXT,
    ReplyId INTEGER,
    ViaBot TEXT,
    Quote TEXT,
    content TEXT,
    StickerId TEXT,
    StickerEmoji TEXT,
    Photo TEXT,
    Video TEXT,
    Others TEXT NOT NULL
);
"""

const CREATE_TABLE_MEMORIES = """
CREATE TABLE IF NOT EXISTS memories (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    chat_id INTEGER NOT NULL,
    topic TEXT NOT NULL,
    content TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    UNIQUE(chat_id, topic)
);
"""

const INSERT_MESSAGE_SQL = """
INSERT INTO messages (
    msgId, Time, ChatId, Username, UserId, UserFirstName,
    SenderChatId, SenderChatUsername, SenderChatFirstName,
    ReplyId, Quote, ViaBot, content, StickerId, StickerEmoji,
    Photo, Video, Others
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
"""

function initialize_db(db)
    println("Initializing database...")
    DBInterface.execute(db, CREATE_TABLE_SQL)
    DBInterface.execute(db, CREATE_TABLE_MEMORIES)
    println("Database initialized.")
end

message_values(m::DatabaseMessage) = (
    m.msgId,
    m.Time,
    m.ChatId,
    m.Username,
    m.UserId,
    m.UserFirstName,
    m.SenderChatId,
    m.SenderChatUsername,
    m.SenderChatFirstName,
    m.ReplyId,
    m.Quote,
    m.ViaBot,
    m.content,
    m.StickerId,
    m.StickerEmoji,
    m.Photo,
    m.Video,
    m.Others,
)

function insert_message(db, m::DatabaseMessage)
    DBInterface.execute(db, INSERT_MESSAGE_SQL, message_values(m))
end

"""
    to_database_message(msg)

Convert a Telegram `Message` JSON object into a `DatabaseMessage` row.
"""
function to_database_message(msg)
    msgid = Int64(msg[:message_id])
    chat = msg[:chat]
    chatid = Int64(chat[:id])

    from = jget(msg, :from)
    username = as_string(jget(from, :username))
    user_id = as_int(jget(from, :id))
    user_first_name = as_string(jget(from, :first_name))

    sender_chat = jget(msg, :sender_chat)
    sender_id = as_int(jget(sender_chat, :id))
    sender_username = as_string(jget(sender_chat, :username))
    sender_first_name = as_string(jget(sender_chat, :first_name))

    reply = jget(msg, :reply_to_message)
    reply_id = as_int(jget(reply, :message_id))

    quote_obj = jget(msg, :quote)
    quote_text = as_string(jget(quote_obj, :text))

    via_bot = jget(msg, :via_bot)
    via_bot_username = as_string(jget(via_bot, :username))

    text = as_string(jget(msg, :text))

    sticker = jget(msg, :sticker)
    sticker_id = as_string(jget(sticker, :file_id))
    sticker_emoji = as_string(jget(sticker, :emoji))

    photo = best_photo(msg)
    photo_id = as_string(jget(photo, :file_id))

    video = jget(msg, :video)
    video_id = as_string(jget(video, :file_id))

    date_seconds = Int64(msg[:date])
    time_str = Dates.format(Dates.unix2datetime(date_seconds), "yyyy-mm-dd HH:MM:SS")

    others = JSON3.write(msg)

    return DatabaseMessage(
        msgid,
        time_str,
        chatid,
        username,
        user_id,
        user_first_name,
        sender_id,
        sender_username,
        sender_first_name,
        reply_id,
        quote_text,
        via_bot_username,
        text,
        sticker_id,
        sticker_emoji,
        photo_id,
        video_id,
        String(others),
    )
end

function _row_string(value)
    (value === nothing || value === missing) && return missing
    return String(value)
end

function _row_int(value)
    (value === nothing || value === missing) && return missing
    return Int64(value)
end

function _row_to_message(row)
    return DatabaseMessage(
        Int64(row.msgId),
        String(row.Time),
        Int64(row.ChatId),
        _row_string(row.Username),
        _row_int(row.UserId),
        _row_string(row.UserFirstName),
        _row_int(row.SenderChatId),
        _row_string(row.SenderChatUsername),
        _row_string(row.SenderChatFirstName),
        _row_int(row.ReplyId),
        _row_string(row.Quote),
        _row_string(row.ViaBot),
        _row_string(row.content),
        _row_string(row.StickerId),
        _row_string(row.StickerEmoji),
        _row_string(row.Photo),
        _row_string(row.Video),
        String(row.Others),
    )
end

"""
    fetch_messages_after(db, chat_id, after_msg_id; limit=20)

Return logged messages for `chat_id` with a Telegram message id strictly
greater than `after_msg_id`, ordered oldest first.
"""
const MESSAGE_COLUMNS = """
    msgId, Time, ChatId, Username, UserId, UserFirstName,
    SenderChatId, SenderChatUsername, SenderChatFirstName,
    ReplyId, Quote, ViaBot, content, StickerId, StickerEmoji,
    Photo, Video, Others
"""

function _query_messages(db, sql::AbstractString, params)
    result = DatabaseMessage[]
    for row in DBInterface.execute(db, sql, params)
        push!(result, _row_to_message(row))
    end
    return result
end

function fetch_messages_after(db, chat_id::Integer, after_msg_id::Integer;
                              limit::Integer = 20)
    return _query_messages(
        db,
        "SELECT $MESSAGE_COLUMNS FROM messages " *
        "WHERE ChatId = ? AND msgId > ? " *
        "ORDER BY msgId ASC, id ASC LIMIT ?",
        (Int64(chat_id), Int64(after_msg_id), Int(limit)),
    )
end

"""
    fetch_messages_around(db, chat_id, msg_id; before=5, after=5)

Return up to `before` messages before `msg_id`, the message itself when
present, and up to `after` messages after it, ordered chronologically.
"""
function fetch_messages_around(db, chat_id::Integer, msg_id::Integer;
                               before::Integer = 5, after::Integer = 5)
    nbefore = clamp(Int(before), 0, 50)
    nafter = clamp(Int(after), 0, 50)

    before_msgs = nbefore == 0 ? DatabaseMessage[] : _query_messages(
        db,
        "SELECT $MESSAGE_COLUMNS FROM messages " *
        "WHERE ChatId = ? AND msgId < ? " *
        "ORDER BY msgId DESC, id DESC LIMIT ?",
        (Int64(chat_id), Int64(msg_id), nbefore),
    )
    reverse!(before_msgs)

    center_msgs = _query_messages(
        db,
        "SELECT $MESSAGE_COLUMNS FROM messages " *
        "WHERE ChatId = ? AND msgId = ? " *
        "ORDER BY id ASC LIMIT 1",
        (Int64(chat_id), Int64(msg_id)),
    )

    after_msgs = nafter == 0 ? DatabaseMessage[] : _query_messages(
        db,
        "SELECT $MESSAGE_COLUMNS FROM messages " *
        "WHERE ChatId = ? AND msgId > ? " *
        "ORDER BY msgId ASC, id ASC LIMIT ?",
        (Int64(chat_id), Int64(msg_id), nafter),
    )

    result = DatabaseMessage[]
    append!(result, before_msgs)
    append!(result, center_msgs)
    append!(result, after_msgs)
    return result
end

"""
    max_message_id(db, chat_id)

Return the largest logged Telegram message id for `chat_id`, or 0 when empty.
"""
function max_message_id(db, chat_id::Integer)
    # Iterate directly: collecting SQLite.jl rows can read stale/missing values
    # after the cursor is finalized.
    for row in DBInterface.execute(
        db,
        "SELECT msgId FROM messages WHERE ChatId = ? ORDER BY msgId DESC, id DESC LIMIT 1",
        (Int64(chat_id),),
    )
        value = row[:msgId]
        (value === missing || value === nothing) && return Int64(0)
        return Int64(value)
    end
    return Int64(0)
end

"""
    message_sticker_id(db, chat_id, msg_id)

Return the stored Telegram sticker file id for a specific logged message, or
`nothing` when that message has no sticker.
"""
function message_sticker_id(db, chat_id::Integer, msg_id::Integer)
    for row in DBInterface.execute(
        db,
        "SELECT StickerId FROM messages " *
        "WHERE ChatId = ? AND msgId = ? AND StickerId IS NOT NULL AND StickerId != '' " *
        "ORDER BY id DESC LIMIT 1",
        (Int64(chat_id), Int64(msg_id)),
    )
        value = row[:StickerId]
        return (value === missing || value === nothing) ? nothing : String(value)
    end
    return nothing
end

"""
    message_media_unique_id(m::DatabaseMessage)

Extract the Telegram `file_unique_id` for the message's sticker or best photo
from the raw JSON stored in `Others`, or return `nothing`.
"""
function message_media_unique_id(m::DatabaseMessage)
    isempty(m.Others) && return nothing
    msg = try
        JSON3.read(m.Others)
    catch
        return nothing
    end
    if !ismissing(m.StickerId)
        sticker = jget(msg, :sticker)
        raw = jget(sticker, :file_unique_id)
        (raw !== nothing && raw !== missing && !isempty(String(raw))) &&
            return String(raw)
    end
    if !ismissing(m.Photo)
        photo = best_photo(msg)
        raw = jget(photo, :file_unique_id)
        (raw !== nothing && raw !== missing && !isempty(String(raw))) &&
            return String(raw)
    end
    return nothing
end

"""
    list_memories(db, chat_id)

Return all persistent memory entries for `chat_id`, newest first.
"""
function list_memories(db, chat_id::Integer)
    result = MemoryEntry[]
    for row in DBInterface.execute(
        db,
        "SELECT topic, content, updated_at FROM memories " *
        "WHERE chat_id = ? ORDER BY updated_at DESC, id DESC",
        (Int64(chat_id),),
    )
        push!(result, MemoryEntry(
            String(row[:topic]),
            String(row[:content]),
            String(row[:updated_at]),
        ))
    end
    return result
end

"""
    count_memories(db, chat_id)

Count persistent memory entries for `chat_id`.
"""
function count_memories(db, chat_id::Integer)
    count = 0
    for _ in DBInterface.execute(
        db,
        "SELECT id FROM memories WHERE chat_id = ?",
        (Int64(chat_id),),
    )
        count += 1
    end
    return count
end

"""
    save_memory_entry(db, chat_id, topic, content; max_entries=50)

Insert or update a persistent memory entry for a chat. Returns a status string.
"""
function save_memory_entry(db, chat_id::Integer, topic::AbstractString,
                           content::AbstractString; max_entries::Integer = 50)
    topic_clean = String(strip(topic))
    content_clean = String(strip(content))
    isempty(topic_clean) && error("Memory topic cannot be empty")
    isempty(content_clean) && error("Memory content cannot be empty")

    exists = false
    for _ in DBInterface.execute(
        db,
        "SELECT id FROM memories WHERE chat_id = ? AND topic = ? LIMIT 1",
        (Int64(chat_id), topic_clean),
    )
        exists = true
        break
    end
    if !exists && count_memories(db, chat_id) >= max_entries
        return "Memory limit reached ($max_entries entries). Delete an old memory first."
    end

    now = string(Dates.now())
    DBInterface.execute(
        db,
        """
        INSERT INTO memories (chat_id, topic, content, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(chat_id, topic) DO UPDATE SET
            content = excluded.content,
            updated_at = excluded.updated_at
        """,
        (Int64(chat_id), topic_clean, content_clean, now, now),
    )
    return exists ? "Updated memory [$topic_clean]." : "Saved memory [$topic_clean]."
end

"""
    delete_memory_entry(db, chat_id, topic)

Delete a persistent memory entry by topic. Returns a status string.
"""
function delete_memory_entry(db, chat_id::Integer, topic::AbstractString)
    topic_clean = String(strip(topic))
    isempty(topic_clean) && return "Memory topic cannot be empty."
    exists = false
    for _ in DBInterface.execute(
        db,
        "SELECT id FROM memories WHERE chat_id = ? AND topic = ? LIMIT 1",
        (Int64(chat_id), topic_clean),
    )
        exists = true
        break
    end
    exists || return "No memory found with topic [$topic_clean]."
    DBInterface.execute(
        db,
        "DELETE FROM memories WHERE chat_id = ? AND topic = ?",
        (Int64(chat_id), topic_clean),
    )
    return "Deleted memory [$topic_clean]."
end

"""
    search_history(db, chat_id, keyword, user_name=nothing)

Search logged messages in a chat by keyword and optional username filter.
"""
function search_history(db, chat_id::Integer, keyword::AbstractString,
                        user_name::Union{Nothing,AbstractString} = nothing)
    uname = isnothing(user_name) ? "" : strip(user_name)
    rows = isempty(uname) ?
        DBInterface.execute(
            db,
            "SELECT Username, content, Time FROM messages WHERE ChatId = ? AND content LIKE ? ORDER BY id DESC LIMIT 12",
            (Int64(chat_id), "%$(keyword)%"),
        ) :
        DBInterface.execute(
            db,
            "SELECT Username, content, Time FROM messages WHERE ChatId = ? AND content LIKE ? AND Username LIKE ? ORDER BY id DESC LIMIT 12",
            (Int64(chat_id), "%$(keyword)%", "%$(uname)%"),
        )
    res = reverse(["[$(first(string(r.Time), 16))] $(r.Username): $(r.content)" for r in rows])
    return isempty(res) ? "No matching messages found." : join(res, "\n")
end

end # module Database
