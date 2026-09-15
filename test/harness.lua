-- Test harness for listenbrainz.lua — exercises the plugin logic with a
-- stubbed cliamp API.
--
-- v1.0.4 architecture: event hooks never perform HTTP (they write intents to
-- the store), and all network I/O happens asynchronously via cliamp.exec +
-- curl subprocesses. The harness stubs cliamp.exec.run, records each
-- subprocess, and "completes" them with canned responses via complete_exec().
--
-- Run: lua5.1 test/harness.lua

local http_calls = {}          -- reconstructed { method, url, opts } in order
local exec_pending = {}        -- curl invocations awaiting completion
local http_responder = nil     -- function(method, url, opts) -> body, status
local messages = {}
local store_data = {}
local timers = { after = {}, every = {}, next_id = 0 }
local bindings = {}
local commands = {}
local plugin_cfg = { token = "TEST-TOKEN", username = "testuser" }
local now = os.time()
local plugin_os = { time = function() return now end }
local state = { artist = "", title = "", album = "", duration = 0, position = 0, status = "stopped" }
local plugin_obj = {}

local function record_http(method, url, opts)
    table.insert(http_calls, { method = method, url = url, opts = opts })
end

local json_bodies = {}  -- body string -> decoded table

local cliamp = {
    message = function(msg, dur) table.insert(messages, msg) end,
    log = { info = function() end, warn = function() end, error = function() end,
            debug = function() end },
    track = {
        artist = function() return state.artist end,
        title = function() return state.title end,
        album = function() return state.album end,
    },
    player = {
        duration = function() return state.duration end,
        position = function() return state.position end,
    },
    http = {
        get = function(url, opts)
            record_http("GET", url, opts)
            if http_responder then return http_responder("GET", url, opts) end
            return nil, "no responder"
        end,
        post = function(url, opts)
            record_http("POST", url, opts)
            if http_responder then return http_responder("POST", url, opts) end
            return nil, "no responder"
        end,
    },
    exec = {
        run = function(binary, args, opts)
            -- Startup curl probe: auto-complete immediately.
            if args[1] == "--version" then
                if opts.on_exit then opts.on_exit(0) end
                return { cancel = function() end, alive = function() return false end }
            end
            table.insert(exec_pending, { args = args, opts = opts })
            return { cancel = function() end, alive = function() return true end }
        end,
    },
    json = {
        encode = function(t) return "" end,  -- overridden per test below
        decode = function(body) return json_bodies[body] end,
    },
    store = {
        get = function(k) return store_data[k] end,
        set = function(k, v) store_data[k] = v end,
        delete = function(k) store_data[k] = nil end,
        keys = function()
            local ks = {}
            for k in pairs(store_data) do table.insert(ks, k) end
            table.sort(ks)
            return ks
        end,
        clear = function() store_data = {} end,
    },
    timer = {
        after = function(secs, fn)
            timers.last_delay = secs
            table.insert(timers.after, fn)
            return 0
        end,
        every = function(secs, fn)
            timers.next_id = timers.next_id + 1
            table.insert(timers.every, fn)
            return timers.next_id
        end,
        cancel = function(id) end,
    },
    sleep = function() end,
}

local json_encode = cliamp.json.encode
-- Real JSON encoding for request bodies sent via curl -d.
cliamp.json.encode = function(t)
    local out = {}
    local function enc(v)
        local tv = type(v)
        if tv == "string" then
            return '"' .. v:gsub('["\\]', function(c) return "\\" .. c end) .. '"'
        elseif tv == "number" then
            return tostring(v)
        elseif tv == "boolean" then
            return tostring(v)
        elseif tv == "table" then
            if v[1] ~= nil then
                local parts = {}
                for i = 1, #v do parts[i] = enc(v[i]) end
                return "[" .. table.concat(parts, ",") .. "]"
            end
            local parts = {}
            for k, val in pairs(v) do
                table.insert(parts, enc(k) .. ":" .. enc(val))
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
        return "null"
    end
    return enc(t)
end

local function plugin_register(opts)
    plugin_obj.on = function(self, event, cb)
        plugin_obj["on_" .. event] = cb
        return true
    end
    plugin_obj.config = function(self, key)
        return plugin_cfg[key]
    end
    plugin_obj.bind = function(self, key, desc, cb)
        bindings[key] = cb
        return true
    end
    plugin_obj.command = function(self, name, cb)
        commands[name] = cb
        return true
    end
    return plugin_obj
end

-- Reload the plugin file with a fresh registration (config is captured at
-- load time, just like in cliamp).
local function load_plugin()
    plugin_obj = {}
    bindings = {}
    commands = {}
    timers.after = {}
    timers.every = {}
    local env = { plugin = { register = plugin_register }, cliamp = cliamp,
                  os = plugin_os, string = string, table = table, math = math,
                  pairs = pairs, ipairs = ipairs, pcall = pcall, tostring = tostring,
                  tonumber = tonumber, type = type, select = select, error = error,
                  setmetatable = setmetatable, getmetatable = getmetatable, rawset = rawset,
                  rawget = rawget, next = next, print = print }
    local chunk = assert(loadfile("listenbrainz.lua"))
    setfenv(chunk, env)
    chunk()
end

-- Assertions -------------------------------------------------------------

local failures = 0
local function check(cond, label)
    if cond then
        print("  ok: " .. label)
    else
        failures = failures + 1
        print("  FAIL: " .. label)
    end
end

local function expect_http_count(n, label)
    check(#http_calls == n, label .. " (http calls == " .. n .. ", got " .. #http_calls .. ")")
end

local function last_call()
    return http_calls[#http_calls]
end

local function decode_json(s)
    local function parse()
        local i = 1
        local function ws() while s:sub(i, i):match("%s") do i = i + 1 end end
        local function obj()
            ws()
            if s:sub(i, i) == "{" then
                i = i + 1
                local t = {}
                ws()
                if s:sub(i, i) == "}" then i = i + 1 return t end
                while true do
                    ws()
                    local k = s:match('^"([^"]*)"', i)
                    assert(k); i = i + #k + 2
                    ws(); assert(s:sub(i, i) == ":"); i = i + 1
                    t[k] = obj()
                    ws()
                    local c = s:sub(i, i)
                    if c == "," then i = i + 1
                    elseif c == "}" then i = i + 1 return t
                    else error("bad obj") end
                end
            elseif s:sub(i, i) == "[" then
                i = i + 1
                local t = {}
                ws()
                if s:sub(i, i) == "]" then i = i + 1 return t end
                while true do
                    t[#t + 1] = obj()
                    ws()
                    local c = s:sub(i, i)
                    if c == "," then i = i + 1
                    elseif c == "]" then i = i + 1 return t
                    else error("bad arr") end
                end
            elseif s:sub(i, i) == '"' then
                i = i + 1
                local v = s:match('^([^"]*)"', i)
                assert(v); i = i + #v + 1
                return v
            elseif s:sub(i, i) == "t" then i = i + 4; return true
            elseif s:sub(i, i) == "f" then i = i + 5; return false
            elseif s:sub(i, i) == "n" then i = i + 4; return nil
            else
                local v = s:match("^%-?%d+", i)
                assert(v); i = i + #v
                return tonumber(v)
            end
        end
        return obj()
    end
    return parse()
end

local function ok_response()
    local body = '{"status":"ok"}'
    json_bodies[body] = decode_json(body)
    return body, 200
end

local function msid_response()
    local body = '{"status":"ok","recording_msid":"msid-abc123"}'
    json_bodies[body] = decode_json(body)
    return body, 200
end

local function fire(event, data)
    plugin_obj["on_" .. event](data)
end

local function play_track(artist, title, album, duration)
    fire("track.change", { artist = artist, title = title, album = album, duration = duration })
    fire("playback.state", { status = "playing", artist = artist, title = title,
                             album = album, duration = duration, position = 5 })
end

-- Run the most recently scheduled background flush (the flush schedules the
-- next one at its start, so the chain stays alive).
local function run_flush()
    local fns = timers.after
    if #fns == 0 then return end
    fns[#fns]()
end

-- Complete the next pending curl subprocess: reconstruct the request from the
-- curl args, ask the responder for a response, and deliver it to the plugin's
-- callbacks the way curl's stdout/exit code would.
local function complete_exec()
    local p = table.remove(exec_pending, 1)
    if not p then return end

    local url = p.args[#p.args]
    local method = "GET"
    local body_arg = nil
    for i, a in ipairs(p.args) do
        if a == "-X" and p.args[i + 1] then method = p.args[i + 1] end
        if a == "-d" and p.args[i + 1] then body_arg = p.args[i + 1] end
    end
    local opts = { json = body_arg and decode_json(body_arg) or nil }
    record_http(method, url, opts)

    local body, status = http_responder(method, url, opts)
    if type(status) == "string" then
        -- Transport failure (timeout/hang): curl exits non-zero with stderr.
        if p.opts.on_stderr then p.opts.on_stderr(tostring(status)) end
        p.opts.on_exit(28)
        return
    end
    if p.opts.on_stdout then
        p.opts.on_stdout(tostring(body) .. "\n__LBSTATUS__" .. tostring(status))
    end
    p.opts.on_exit(0)
end

-- Complete all pending curl subprocesses.
local function drain_execs()
    while #exec_pending > 0 do
        complete_exec()
    end
end

local function reset(responder)
    http_calls = {}
    exec_pending = {}
    messages = {}
    store_data = {}
    json_bodies = {}
    timers.after = {}
    timers.last_delay = nil
    http_responder = responder
    state.artist = ""; state.title = ""; state.album = ""
    state.duration = 0; state.position = 0
end

print("== registration ==")
load_plugin()
check(plugin_obj["on_app.start"] ~= nil, "registered app.start hook")
check(plugin_obj["on_track.change"] ~= nil, "registered track.change hook")
check(plugin_obj["on_playback.state"] ~= nil, "registered playback.state hook")
check(plugin_obj["on_track.scrobble"] ~= nil, "registered track.scrobble hook")
check(bindings["*"] ~= nil, "bound * (love)")
check(bindings["#"] ~= nil, "bound # (pin)")
check(bindings["&"] ~= nil, "bound & (mode)")
check(commands.status ~= nil, "registered status command")
check(commands.test ~= nil, "registered test command")

print("== hooks never block on HTTP ==")
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    if url:find("listen-count", 1, true) then
        local body = '{"payload":{"count":1234}}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
fire("track.scrobble", { artist = "Blur", title = "Song 2", album = "Blur",
                         duration = 201, played_secs = 150 })
expect_http_count(0, "play + scrobble events make zero http calls")

print("== buffered now playing ==")
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    if url:find("playing-now/delete", 1, true) then return ok_response() end
    return nil, 500
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
expect_http_count(0, "play event only buffers the intent")
check(timers.last_delay == 0.1, "now playing requests an immediate flush")
run_flush()
complete_exec()
expect_http_count(1, "flush submits playing_now via curl")
local call = last_call()
check(call.method == "POST" and call.url:find("return_msid=true", 1, true),
    "playing_now submitted with return_msid=true")
check(call.opts.json.listen_type == "playing_now", "listen_type == playing_now")
check(call.opts.json.payload[1].track_metadata.artist_name == "Blur", "artist_name set")
check(call.opts.json.payload[1].track_metadata.track_name == "Song 2", "track_name set")
check(call.opts.json.payload[1].track_metadata.additional_info.duration_ms == 201000,
    "duration_ms set")
check(store_data.last_now_playing_key == "Blur|Song 2", "last_now_playing_key recorded")
check(store_data.pending_now_playing == nil, "pending intent consumed")
check(store_data.msid_cache ~= nil and store_data.msid_cache.msid == "msid-abc123",
    "recording_msid cached for love/pin")
-- repeat playing events: no duplicate submissions
run_flush()
drain_execs()
expect_http_count(1, "no duplicate playing_now for same track")
-- pause keeps the badge; nothing to flush
fire("playback.state", { status = "paused", position = 30 })
run_flush()
drain_execs()
expect_http_count(1, "pause buffers no work")
-- stop clears once
fire("playback.state", { status = "stopped", position = 32 })
run_flush()
complete_exec()
expect_http_count(2, "stop clears playing now")
call = last_call()
check(call.method == "POST" and call.url:find("playing-now/delete", 1, true),
    "delete endpoint used")
check(call.opts.json.client == "cliamp-listenbrainz", "delete scoped to our client")
check(store_data.last_now_playing_key == nil, "now-playing state cleared after stop")
-- repeated stops: nothing to clear again
fire("playback.state", { status = "stopped", position = 33 })
run_flush()
drain_execs()
expect_http_count(2, "repeated stop events flush nothing")

print("== now playing changes during an in-flight request ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return ok_response()
end)
fire("app.start")
play_track("First", "Song", "", 180)
run_flush()  -- starts First asynchronously
fire("track.change", { artist = "Second", title = "Song", duration = 180 })
fire("playback.state", { status = "playing", artist = "Second", title = "Song",
                          duration = 180, position = 1 })
complete_exec()  -- First completes after Second became pending
check(store_data.pending_now_playing ~= nil
    and store_data.pending_now_playing.key == "Second|Song",
    "older completion preserves newer now-playing intent")
run_flush()
complete_exec()
check(store_data.last_now_playing_key == "Second|Song", "newer now-playing intent is submitted")
expect_http_count(2, "both now-playing updates submitted")

print("== same track resumes while now playing is in flight ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return ok_response()
end)
fire("app.start")
play_track("Same", "Song", "", 180)
run_flush()  -- starts the first Same submission
fire("playback.state", { status = "stopped", artist = "Same", title = "Song",
                          duration = 180, position = 2 })
play_track("Same", "Song", "", 180)
complete_exec()
check(store_data.pending_clear_now_playing == nil, "resume cancels queued clear")
check(store_data.pending_now_playing ~= nil, "older same-key completion preserves newer intent")
run_flush()
drain_execs()
expect_http_count(1, "successful in-flight submit satisfies resumed same track")
check(store_data.pending_now_playing == nil, "redundant resumed intent is consumed")

print("== new track cancels a queued clear ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return ok_response()
end)
fire("app.start")
play_track("First", "Song", "", 180)
run_flush()
complete_exec()
fire("playback.state", { status = "stopped", artist = "First", title = "Song",
                          duration = 180, position = 2 })
play_track("Second", "Song", "", 180)
check(store_data.pending_clear_now_playing == nil, "new track cancels queued clear")
run_flush()
complete_exec()
expect_http_count(2, "new track submits without a stale clear request")
check(not http_calls[2].url:find("playing%-now/delete"), "second request is now playing, not clear")

print("== stop drops an unsent now playing intent ==")
load_plugin()
reset(function() return ok_response() end)
fire("app.start")
play_track("Stopped", "Before Flush", "", 180)
fire("playback.state", { status = "stopped", artist = "Stopped", title = "Before Flush",
                          duration = 180, position = 2 })
run_flush()
drain_execs()
expect_http_count(0, "stopped track is not submitted as now playing")
check(store_data.pending_now_playing == nil, "stop removes pending now-playing intent")

print("== buffered scrobble ==")
reset(function(method, url, opts)
    if url:find("listen-count", 1, true) then
        local body = '{"payload":{"count":1234}}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
fire("app.start")
fire("track.change", { artist = "Blur", title = "Song 2", album = "Blur", duration = 201 })
fire("track.scrobble", { artist = "Blur", title = "Song 2", album = "Blur",
                         duration = 201, played_secs = 150 })
check(#store_data.pending == 1, "scrobble queued in store")
expect_http_count(0, "scrobble event makes no http calls")
run_flush()
complete_exec()
complete_exec()  -- submit, then stats fetch
expect_http_count(2, "flush submits scrobble + fetches stats")
local submit = http_calls[1]
check(submit.url == "https://api.listenbrainz.org/1/submit-listens", "scrobble URL")
check(submit.opts.json.listen_type == "single", "scrobble listen_type == single")
local track = submit.opts.json.payload[1]
check(track.listened_at == now - 150, "listened_at points at track start")
check(track.track_metadata.additional_info.duration_ms == 201000, "duration_ms in additional_info")
local stats = http_calls[2]
check(stats.method == "GET" and stats.url:find("listen-count", 1, true),
    "stats listen-count fetched after flush")
check(store_data.pending == nil or #store_data.pending == 0, "queue drained after flush")
check(store_data.counts["Blur|Song 2"] == 1, "local listen count incremented")
local has_primary = false
for _, m in ipairs(messages) do
    if m:find("Scrobble Sent: Blur - Song 2", 1, true) then has_primary = true end
end
check(has_primary, "scrobble success message shown")
local has_stats = false
for _, m in ipairs(messages) do if m:find("Total: 1,234", 1, true) then has_stats = true end end
check(has_stats, "stats message shows formatted total")
-- second scrobble of same track blocked by has_scrobbled_current
fire("track.scrobble", { artist = "Blur", title = "Song 2", album = "Blur",
                         duration = 201, played_secs = 200 })
check(#(store_data.pending or {}) == 0, "no double scrobble for same track")

print("== buffered scrobble batch uses import ==")
reset(function() return ok_response() end)
store_data.pending = {
    { listened_at = 1, track_metadata = { artist_name = "A", track_name = "One" } },
    { listened_at = 2, track_metadata = { artist_name = "B", track_name = "Two" } },
}
fire("app.start")
run_flush()
complete_exec()
complete_exec()  -- submit, then stats fetch
expect_http_count(2, "batch flush submits scrobbles + fetches stats")
submit = http_calls[1]
check(submit.opts.json.listen_type == "import", "batch listen_type == import")
check(#submit.opts.json.payload == 2, "batch includes all queued listens")
check(#(store_data.pending or {}) == 0, "batch queue drained after flush")

print("== live stream track transitions ==")
load_plugin()
reset(function() return ok_response() end)
fire("app.start")
fire("track.change", { title = "Digitalis", duration = 0, stream = true })
fire("playback.state", { status = "playing", artist = "Guitar", title = "Heretogether",
                          duration = 0, position = 10, stream = true })
fire("playback.state", { status = "playing", artist = "Guitar", title = "Heretogether",
                          duration = 0, position = 25, stream = true })
check(#(store_data.pending or {}) == 0, "repeated stream metadata does not scrobble")
fire("playback.state", { status = "playing", artist = "Ketsa", title = "Folded live",
                          duration = 0, position = 45, stream = true })
check(#(store_data.pending or {}) == 1, "stream transition scrobbles previous song after 30s")
local stream_listen = store_data.pending[1]
check(stream_listen.track_metadata.artist_name == "Guitar", "stream scrobble keeps previous artist")
check(stream_listen.track_metadata.track_name == "Heretogether", "stream scrobble keeps previous title")
check(stream_listen.track_metadata.additional_info.duration_ms == nil,
    "stream scrobble omits unknown duration")
check(stream_listen.listened_at == now - 35,
    "stream scrobble timestamp uses per-song elapsed time")
fire("track.scrobble", { title = "Digitalis", duration = 0, played_secs = 240, stream = true })
check(#store_data.pending == 1, "core station scrobble does not duplicate stream song")
fire("playback.state", { status = "stopped", artist = "Ketsa", title = "Folded live",
                          duration = 0, position = 80, stream = true })
check(#store_data.pending == 2, "stopping scrobbles current stream song after 30s")
check(store_data.pending[2].track_metadata.artist_name == "Ketsa"
    and store_data.pending[2].track_metadata.track_name == "Folded live",
    "stop scrobble uses current stream metadata")

print("== short live stream tracks are skipped ==")
load_plugin()
reset(function() return ok_response() end)
fire("app.start")
fire("track.change", { title = "Digitalis", duration = 0, stream = true })
fire("playback.state", { status = "playing", artist = "Short", title = "Interlude",
                          duration = 0, position = 100, stream = true })
fire("playback.state", { status = "playing", artist = "Next", title = "Song",
                          duration = 0, position = 120, stream = true })
check(#(store_data.pending or {}) == 0, "stream song under 30s is not scrobbled")

print("== live stream exit and quit ==")
load_plugin()
reset(function() return ok_response() end)
fire("app.start")
fire("track.change", { title = "Digitalis", duration = 0, stream = true })
fire("playback.state", { status = "playing", artist = "Exit", title = "Song",
                          duration = 0, position = 0, stream = true })
now = now + 45
state.position = 0
fire("track.change", { artist = "Local", title = "Next", duration = 180, stream = false })
check(#(store_data.pending or {}) == 1, "leaving a stream uses wall time after position reset")
check(store_data.pending[1].listened_at == now - 45, "track change preserves stream start time")

load_plugin()
reset(function() return ok_response() end)
fire("app.start")
fire("track.change", { title = "Digitalis", duration = 0, stream = true })
fire("playback.state", { status = "playing", artist = "Final", title = "Song",
                          duration = 0, position = 0, stream = true })
now = now + 35
fire("app.quit", {})
check(#(store_data.pending or {}) == 1, "quit persists eligible final stream song")

print("== finite streamed tracks use core scrobble ==")
load_plugin()
reset(function() return ok_response() end)
fire("app.start")
fire("track.change", { artist = "Plex Artist", title = "Plex Song",
                        duration = 201, stream = true })
fire("track.scrobble", { artist = "Plex Artist", title = "Plex Song",
                          duration = 201, played_secs = 150, stream = true })
check(#(store_data.pending or {}) == 1, "finite streamed provider queues core scrobble")
check(store_data.pending[1].track_metadata.track_name == "Plex Song",
    "finite streamed provider keeps track metadata")

print("== failure keeps queue and backs off ==")
reset(function()
    return nil, 429
end)
fire("app.start")
fire("track.change", { artist = "Radiohead", title = "Karma Police", duration = 264 })
fire("track.scrobble", { artist = "Radiohead", title = "Karma Police",
                         duration = 264, played_secs = 200 })
run_flush()
complete_exec()
expect_http_count(1, "flush attempts submit once")
check(#store_data.pending == 1, "failed scrobble stays queued")
check(store_data.backoff_until ~= nil, "429 schedules backoff")
run_flush()
drain_execs()
expect_http_count(1, "flush skipped while backoff active")
-- backoff clears; queue flushes
reset(function() return ok_response() end)
store_data.pending = { { listened_at = 1,
    track_metadata = { artist_name = "R", track_name = "K" } } }
store_data.backoff_until = 0
fire("app.start")
run_flush()
complete_exec()
check(#(store_data.pending or {}) == 0, "queued listen flushed after backoff")

print("== modes ==")
load_plugin()
reset(function() return nil, 500 end)
fire("app.start")
bindings["&"]()  -- normal -> silent
bindings["&"]()  -- silent -> off
play_track("X", "Y", "", 100)
fire("track.scrobble", { artist = "X", title = "Y", duration = 100, played_secs = 80 })
run_flush()
drain_execs()
expect_http_count(0, "no API calls in off mode")
bindings["&"]()  -- off -> normal
play_track("X", "Y", "", 100)
run_flush()
complete_exec()
expect_http_count(1, "API calls resume in normal mode")

print("== love with cached msid ==")
load_plugin()
local love_score = 0
reset(function(method, url, opts)
    if url:find("get-feedback-for-recordings", 1, true) then
        local body = '{"count":1,"feedback":[{"recording_msid":"msid-abc123","score":' .. love_score .. '}]}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    if url:find("feedback/recording-feedback", 1, true) then
        love_score = opts.json.score
        return ok_response()
    end
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return ok_response()
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
run_flush()
complete_exec()  -- cache msid via playing_now
expect_http_count(1, "playing_now submitted (caches msid)")
bindings["*"]()  -- starts the async love chain: feedback query, then POST
complete_exec()  -- feedback query
complete_exec()  -- feedback POST
expect_http_count(3, "love uses feedback query + submission")
local love_post = http_calls[3]
check(love_post.method == "POST" and love_post.url:find("feedback/recording-feedback", 1, true),
    "love POSTs feedback")
check(love_post.opts.json.recording_msid == "msid-abc123", "feedback uses cached msid")
check(love_post.opts.json.score == 1, "love sends score 1")
local loved_msg = false
for _, m in ipairs(messages) do if m:find("Loved: Blur - Song 2", 1, true) then loved_msg = true end end
check(loved_msg, "love message shown")
-- toggle again -> unlove
bindings["*"]()
complete_exec()
complete_exec()
check(http_calls[#http_calls].opts.json.score == 0, "second toggle sends score 0")

print("== love via metadata lookup (no cached msid) ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("metadata/lookup", 1, true) then
        local body = '{"artist_credit_name":"Blur","recording_mbid":"mbid-987","recording_name":"Song 2"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    if url:find("get-feedback-for-recordings", 1, true) then
        local body = '{"count":0,"feedback":[]}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
run_flush()
complete_exec()  -- playing_now (no msid in this responder)
bindings["*"]()
complete_exec()  -- metadata lookup
complete_exec()  -- feedback query
complete_exec()  -- feedback POST
expect_http_count(4, "love falls back to metadata lookup")
local love_mbid = nil
for _, c in ipairs(http_calls) do
    if c.method == "POST" and c.url:find("feedback/recording-feedback", 1, true) then love_mbid = c end
end
check(love_mbid ~= nil and love_mbid.opts.json.recording_mbid == "mbid-987",
    "feedback uses lookup mbid")

print("== pin ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("pins/current", 1, true) then
        local body = '{"pinned_recording":{"recording_msid":"other-msid"}}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return ok_response()
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
run_flush()
complete_exec()  -- playing_now (caches msid)
bindings["#"]()
complete_exec()  -- pins/current
complete_exec()  -- pin POST
expect_http_count(3, "pin queries current pin then posts")
call = last_call()
check(call.method == "POST" and call.url:find("/pin", 1, true), "pin POSTs /pin")
check(call.opts.json.recording_msid == "msid-abc123", "pin body has recording_msid")
local pinned_msg = false
for _, m in ipairs(messages) do if m:find("Pinned", 1, true) then pinned_msg = true end end
check(pinned_msg, "pin message shown")

print("== transport failures never crash the plugin ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return nil, "curl: (28) operation timed out"
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
run_flush()
complete_exec()  -- playing_now OK
expect_http_count(1, "playing_now flushed OK")
fire("playback.state", { status = "stopped", position = 30 })
run_flush()
complete_exec()  -- delete times out -> transport failure -> curl exit 28
check(true, "flush survived a timed-out curl (no crash)")
check(store_data.backoff_until ~= nil, "timed-out delete schedules backoff")
-- chain stays alive: clear backoff, next flush retries the pending delete
store_data.backoff_until = 0
run_flush()
complete_exec()
expect_http_count(3, "flush chain alive after transport failure (delete retried)")

print("== no token ==")
plugin_cfg.token = nil
load_plugin()
reset(function() return nil, 500 end)
fire("app.start")
play_track("X", "Y", "", 100)
fire("track.scrobble", { artist = "X", title = "Y", duration = 100, played_secs = 80 })
run_flush()
drain_execs()
expect_http_count(0, "no API calls without token")
local test_out = commands.test()
check(test_out:find("no token", 1, true), "test command reports missing token")
plugin_cfg.token = "TEST-TOKEN"

print("== status + test commands ==")
load_plugin()
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then return msid_response() end
    return ok_response()
end)
fire("app.start")
play_track("Blur", "Song 2", "Blur", 201)
local status_out = commands.status()
check(status_out:find("token: configured", 1, true), "status command reports token")
check(status_out:find("mode: normal", 1, true), "status command reports mode")
check(status_out:find("current: Blur - Song 2", 1, true), "status command reports current track")
local test_out2 = commands.test()
check(test_out2:find("OK", 1, true), "test command verifies token via playing_now")

print("")
if failures == 0 then
    print("ALL TESTS PASSED")
else
    print(failures .. " TEST(S) FAILED")
    os.exit(1)
end
