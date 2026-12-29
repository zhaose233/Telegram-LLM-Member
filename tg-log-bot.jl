#!/usr/bin/env julia
# Make the package loadable even when the script is invoked from another directory.
pushfirst!(LOAD_PATH, @__DIR__)

using TgLogBot

TgLogBot.main(ARGS)
