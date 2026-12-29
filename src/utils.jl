module Utils

export jget, as_string, as_int, best_photo, truncate_text

"""
    jget(obj, key, default=nothing)

Safely read `key` from a `JSON3.Object`. Returns `default` when `obj` is
`nothing`/`missing` or does not contain the key.
"""
function jget(obj, key::Symbol, default=nothing)
    (obj === nothing || obj === missing) && return default
    return haskey(obj, key) ? obj[key] : default
end

"""
    as_string(value)

Convert a nullable JSON value to `String` or `missing`.
"""
as_string(x) = (x === nothing || x === missing) ? missing : String(x)

"""
    as_int(value)

Convert a nullable JSON value to `Int64` or `missing`.
"""
as_int(x) = (x === nothing || x === missing) ? missing : Int64(x)

"""
    best_photo(msg)

Return the largest photo size attached to a Telegram message, or `nothing`.
"""
function best_photo(msg)
    photos = jget(msg, :photo)
    (photos === nothing || isempty(photos)) && return nothing
    best = photos[1]
    best_width = Int64(something(jget(best, :width), 0))
    for p in photos
        width = Int64(something(jget(p, :width), 0))
        if width > best_width
            best = p
            best_width = width
        end
    end
    return best
end

"""
    truncate_text(text, maxlen=4096)

Truncate text to at most `maxlen` characters, appending an ellipsis when cut.
"""
function truncate_text(s::AbstractString, maxlen::Integer = 4096)
    length(s) <= maxlen && return String(s)
    return String(first(s, maxlen - 1)) * "…"
end

end # module Utils
