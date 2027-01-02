using Test
using Dates
using HTTP
using JSON3
using SQLite
using DBInterface
using TgLogBot
using PromptingTools

@testset "TgLogBot" begin
    @testset "config parsing" begin
        mktempdir() do dir
            path = joinpath(dir, "config.toml")
            write(path, """
            [bot]
            token = "abc:123"
            admin = "someone"
            database = "custom.db"
            """)
            cfg = load_config(path)
            @test cfg.token == "abc:123"
            @test cfg.admin == "someone"
            @test cfg.admin_id === nothing
            @test cfg.database == "custom.db"
            @test cfg.download_photos === true
            @test cfg.download_stickers === true
            @test cfg.thought_chat_id === nothing
            @test cfg.max_memory_entries == 50
            @test cfg.photo_dir == "photos"
            @test cfg.poll_timeout == 30
            @test admin_chat_id(cfg) == "@someone"

            write(path, """
            [bot]
            token = "abc:123"
            admin = "someone"
            admin_id = 42
            database = "custom.db"
            download_photos = false
            download_stickers = false
            photo_dir = "media/pics"
            poll_timeout = 5
            [agent]
            thought_chat_id = -1002
            """)
            cfg = load_config(path)
            @test cfg.admin_id == 42
            @test cfg.download_photos === false
            @test cfg.download_stickers === false
            @test cfg.thought_chat_id == -1002
            @test cfg.photo_dir == "media/pics"
            @test cfg.poll_timeout == 5
            @test admin_chat_id(cfg) == 42
        end
    end

    @testset "message logging and photo download (mock API)" begin
        mktempdir() do dir
            requests = Any[]
            handler = function (req)
                target = String(req.target)
                body = String(copy(req.body))
                push!(requests, (method = String(req.method), target = target, body = body))
                if occursin("/getFile", target)
                    return HTTP.Response(200, ["Content-Type" => "application/json"],
                        """{"ok":true,"result":{"file_id":"photo-big","file_unique_id":"UNIQ1","file_path":"photos/file_7.jpg"}}""")
                elseif occursin("/file/botTESTTOKEN/", target)
                    return HTTP.Response(200, ["Content-Type" => "image/jpeg"], "FAKEJPEGDATA")
                elseif occursin("/sendMessage", target)
                    return HTTP.Response(200, ["Content-Type" => "application/json"],
                        """{"ok":true,"result":{"message_id":1,"date":0,"chat":{"id":1,"type":"private"},"text":"ok"}}""")
                elseif occursin("/getUpdates", target)
                    return HTTP.Response(200, ["Content-Type" => "application/json"],
                        """{"ok":true,"result":[]}""")
                else
                    return HTTP.Response(404, "unknown method")
                end
            end

            server = HTTP.serve!(handler, "127.0.0.1", 0; listenany = true)
            try
                port = hasproperty(server, :bound_port) ? server.bound_port : Int(server.listener.addr.port)
                client = TgLogBot.TelegramClient("TESTTOKEN", "http://127.0.0.1:$(port)")
                db_path = joinpath(dir, "log.db")
                photo_dir = joinpath(dir, "photos")
                cfg = BotConfig("TESTTOKEN", "admin", 12345, db_path, true, photo_dir, 30)

                db = SQLite.DB(db_path)
                initialize_db(db)

                update_json = """
                {"update_id":100,"message":{
                    "message_id":7,
                    "date":1746029022,
                    "chat":{"id":-1001687785734,"title":"Test Group","type":"supergroup"},
                    "from":{"id":55,"first_name":"Alice","username":"alice"},
                    "text":"hello world",
                    "reply_to_message":{"message_id":6,"date":1746029000,"chat":{"id":-1001687785734,"type":"supergroup"}},
                    "quote":{"text":"quoted text"},
                    "via_bot":{"id":9,"first_name":"Bot","username":"somebot"},
                    "photo":[
                        {"file_id":"photo-small","file_unique_id":"S1","width":100,"height":100},
                        {"file_id":"photo-big","file_unique_id":"UNIQ1","width":800,"height":600},
                        {"file_id":"photo-mid","file_unique_id":"M1","width":320,"height":240}
                    ]
                }}
                """
                update = JSON3.read(update_json)
                process_update(db, client, cfg, update)

                rows = []
                for row in DBInterface.execute(db, "SELECT msgId, Time, ChatId, Username, UserId, UserFirstName, ReplyId, Quote, ViaBot, content, Photo, Others FROM messages")
                    push!(rows, (
                        msgId = row[:msgId], Time = row[:Time], ChatId = row[:ChatId],
                        Username = row[:Username], UserId = row[:UserId],
                        UserFirstName = row[:UserFirstName], ReplyId = row[:ReplyId],
                        Quote = row[:Quote], ViaBot = row[:ViaBot],
                        content = row[:content], Photo = row[:Photo], Others = row[:Others],
                    ))
                end
                @test length(rows) == 1
                r = rows[1]
                @test r.msgId == 7
                expected_time = Dates.format(Dates.unix2datetime(1746029022), "yyyy-mm-dd HH:MM:SS")
                @test r.Time == expected_time
                @test r.ChatId == -1001687785734
                @test r.Username == "alice"
                @test r.UserId == 55
                @test r.UserFirstName == "Alice"
                @test r.ReplyId == 6
                @test r.Quote == "quoted text"
                @test r.ViaBot == "somebot"
                @test r.content == "hello world"
                @test r.Photo == "photo-big"
                others = JSON3.read(r.Others)
                @test others[:message_id] == 7
                @test others[:text] == "hello world"

                # Photo download used the largest photo's file_id and saved bytes.
                @test any(req -> occursin("/getFile", req.target) &&
                                 JSON3.read(req.body)[:file_id] == "photo-big", requests)
                expected_file = joinpath(photo_dir, "-1001687785734", "UNIQ1.jpg")
                @test isfile(expected_file)
                @test read(expected_file, String) == "FAKEJPEGDATA"

                # Second process of same update skips re-downloading the file.
                n_file_downloads = count(req -> occursin("/file/botTESTTOKEN/", req.target), requests)
                process_update(db, client, cfg, update)
                @test count(req -> occursin("/file/botTESTTOKEN/", req.target), requests) == n_file_downloads

                # getUpdates payload handling.
                updates = get_updates(client, 0; timeout_sec = 1)
                @test isempty(updates)
                last_get = requests[end]
                @test occursin("/getUpdates", last_get.target)
                @test JSON3.read(last_get.body)[:timeout] == 1
                @test !haskey(JSON3.read(last_get.body), :offset)

                updates = get_updates(client, 101; timeout_sec = 1)
                last_get = requests[end]
                @test JSON3.read(last_get.body)[:offset] == 101

                close(db)

                # Simulate a DB error: the admin should receive a Telegram message.
                bad_db = SQLite.DB(joinpath(dir, "bad.db"))
                initialize_db(bad_db)
                close(bad_db)
                process_update(bad_db, client, cfg, update)
                sent = [req for req in requests if occursin("/sendMessage", req.target)]
                @test !isempty(sent)
                payload = JSON3.read(sent[end].body)
                @test payload[:chat_id] == 12345
                @test occursin("Error inserting message into database", payload[:text])
            finally
                HTTP.forceclose(server)
            end
        end
    end

    @testset "agent config, tools, and sessions" begin
        mktempdir() do dir
            path = joinpath(dir, "config.toml")
            write(path, join([
                "[bot]",
                "token = \"abc:123\"",
                "database = \"log.db\"",
                "[agent]",
                "enabled = true",
                "chat_ids = [-1001, -1002]",
                "thought_chat_id = -1002",
                "system_prompt = \"\"\"",
                "first line",
                "second line",
                "\"\"\"",
                "max_steps = 4",
                "default_sleep_minutes = 7",
                "max_batch_messages = 5",
                "max_images_per_turn = 2",
                "max_memory_entries = 12",
                "sessions_dir = \"custom_sessions\"",
                "[llm]",
                "base_url = \"http://127.0.0.1:9999/v1\"",
                "model = \"test-model\"",
                "timeout = 45",
                "context_window = 4096",
                "reserve_tokens = 1000",
                "keep_recent_tokens = 800",
                "temperature = 0.2",
                "max_tokens = 300",
            ], "\n") * "\n")
            cfg = load_config(path)
            @test cfg.agent_enabled === true
            @test cfg.agent_chat_ids == [-1001, -1002]
            @test cfg.thought_chat_id == -1002
            @test occursin("first line", cfg.system_prompt)
            @test occursin("second line", cfg.system_prompt)
            @test cfg.max_steps == 4
            @test cfg.default_sleep_minutes == 7
            @test cfg.max_batch_messages == 5
            @test cfg.max_images_per_turn == 2
            @test cfg.max_memory_entries == 12
            @test cfg.sessions_dir == "custom_sessions"
            @test cfg.llm_base_url == "http://127.0.0.1:9999/v1"
            @test cfg.llm_model == "test-model"
            @test cfg.llm_timeout == 45
            @test cfg.context_window == 4096
            @test cfg.reserve_tokens == 1000
            @test cfg.keep_recent_tokens == 800
            @test cfg.llm_temperature == 0.2
            @test cfg.llm_max_tokens == 300

            db = SQLite.DB(joinpath(dir, "agent.db"))
            initialize_db(db)
            msg7 = to_database_message(JSON3.read(
                """{"message_id":7,"date":1746029022,"chat":{"id":-1001,"type":"supergroup"},"from":{"id":55,"first_name":"Alice","username":"alice"},"text":"hello world"}"""))
            msg8 = to_database_message(JSON3.read(
                """{"message_id":8,"date":1746029023,"chat":{"id":-1001,"type":"supergroup"},"from":{"id":56,"first_name":"Bob","username":"bob"},"text":"second message"}"""))
            insert_message(db, msg7)
            insert_message(db, msg8)
            msg9 = to_database_message(JSON3.read(
                """{"message_id":9,"date":1746029024,"chat":{"id":-1001,"type":"supergroup"},"from":{"id":57,"first_name":"Cara"},"sticker":{"file_id":"sticker1","file_unique_id":"SU1","emoji":"😀","is_animated":false,"is_video":false}}"""))
            insert_message(db, msg9)
            @test max_message_id(db, -1001) == 9
            @test message_sticker_id(db, -1001, 9) == "sticker1"
            @test message_sticker_id(db, -1001, 8) === nothing
            msgs = fetch_messages_after(db, -1001, 7)
            @test length(msgs) == 2
            @test msgs[1].msgId == 8
            @test msgs[2].msgId == 9
            @test [m.msgId for m in fetch_messages_around(db, -1001, 8; before = 1, after = 0)] == [7, 8]
            @test occursin("msg_id=8", TgLogBot.get_messages_around(db, -1001, 8, 1, 1))
            @test occursin("Saved", TgLogBot.Agent.save_memory(db, -1001, cfg, "topic", "memory content"))
            @test count_memories(db, -1001) == 1
            @test occursin("memory content", join([m.content for m in list_memories(db, -1001)], "\n"))
            @test occursin("Updated", TgLogBot.Agent.save_memory(db, -1001, cfg, "topic", "updated memory"))
            @test list_memories(db, -1001)[1].content == "updated memory"
            prompt_with_memory = build_system_prompt_with_memory("base prompt", list_memories(db, -1001))
            @test occursin("base prompt", prompt_with_memory)
            @test occursin("[Persistent Memory]", prompt_with_memory)
            @test occursin("updated memory", prompt_with_memory)
            @test occursin("Deleted", TgLogBot.Agent.delete_memory(db, -1001, "topic"))
            @test isempty(list_memories(db, -1001))
            @test occursin("hello world", search_history(db, -1001, "hello"))

            state = TgLogBot.AgentState()
            control = TgLogBot.Agent.TurnControl()
            fake_client = TgLogBot.TelegramClient("T", "http://127.0.0.1:1")
            guarded = TgLogBot.Agent.reply_message(
                fake_client, db, -1001, state, control, 7, 7, "stale", false)
            @test occursin("not sent", guarded)
            @test control.interrupted === true

            sessions_dir = joinpath(dir, "sessions")
            sm = open_session(-1001; dir = sessions_dir)
            append_message!(sm, PromptingTools.UserMessage("hello"))
            append_message!(sm, PromptingTools.AIMessage(; content = "hi"))
            append_state!(sm, Dict("last_seen_msg_id" => 8))
            @test restore_state(sm)["last_seen_msg_id"] == 8
            @test length(build_context(sm, "system")) == 3

            sm_bad = open_session(-1003; dir = sessions_dir)
            append_message!(sm_bad, PromptingTools.UserMessage("hello"))
            append_message!(sm_bad, PromptingTools.AIToolRequest(; content = "broken", tool_calls = PromptingTools.ToolMessage[]))
            append_message!(sm_bad, PromptingTools.AIToolRequest(; content = "broken again", tool_calls = PromptingTools.ToolMessage[]))
            bad_ctx = build_context(sm_bad, "system")
            @test length(bad_ctx) == 2
            @test bad_ctx[end] isa PromptingTools.UserMessage

            sm_compact = open_session(-1002; dir = sessions_dir)
            for i in 1:12
                append_message!(sm_compact, PromptingTools.UserMessage("u"^400))
                append_message!(sm_compact, PromptingTools.AIMessage(; content = "a"^400))
            end
            compacted = maybe_compact!(
                sm_compact,
                "system",
                _ -> "summary";
                context_window = 3000,
                reserve_tokens = 1000,
                keep_recent_tokens = 600,
            )
            @test compacted === true
            @test estimate_context_tokens(sm_compact, "system") < 3000
            reloaded = open_session(-1002; dir = sessions_dir)
            @test length(reloaded.entries) == length(sm_compact.entries)
            close(db)
        end
    end

end
