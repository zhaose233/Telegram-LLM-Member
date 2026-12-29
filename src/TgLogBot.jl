module TgLogBot

# Include each concern as a self-contained submodule. Sibling modules import
# each other directly through `TgLogBot.<Module>` in their own files.
include("utils.jl")            # module Utils
include("config.jl")           # module Config
include("database.jl")         # module Database
include("telegram.jl")         # module Telegram
include("session_manager.jl")  # module Sessions
include("llm.jl")              # module LLM
include("agent.jl")            # module Agent
include("bot.jl")              # module Bot

using .Utils
using .Config
using .Database
using .Telegram
using .Sessions
using .LLM
using .Agent
using .Bot

# Re-export each submodule's public API so `using TgLogBot` keeps the original
# top-level interface without duplicating a long hand-written list here.
for mod in (Utils, Config, Database, Telegram, Sessions, LLM, Agent, Bot)
    for sym in names(mod; all = false, imported = false)
        sym === nameof(mod) && continue
        @eval export $sym
    end
end

end # module TgLogBot
