-- Test harness for listenbrainz.lua — exercises the plugin logic with a
-- stubbed cliamp API, recording every HTTP call and asserting payloads.
-- Run: lua5.1 test/harness.lua

local http_calls = {}          -- { method, url, opts }
local http_responder = nil     -- function(method, url, opts) -> body, status
local messages = {}
local store_data = {}
local timers = { after = {}, every = {}, next_id = 0 }
local bindings = {}
local commands = {}
local plugin_cfg = { token = "TEST-TOKEN", username = "testuser" }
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
    json = {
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
        after = function(secs, fn) table.insert(timers.after, fn) return 0 end,
        every = function(secs, fn)
            timers.next_id = timers.next_id + 1
            table.insert(timers.every, fn)
            return timers.next_id
        end,
        cancel = function(id) end,
    },
    sleep = function() end,
}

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
                  os = os, string = string, table = table, math = math,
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

local function ok_response(extra)
    local body = '{"status":"ok"}'
    json_bodies[body] = decode_json(body)
    if extra then json_bodies[body][extra[1]] = extra[2] end
    return body, 200
end

local function fire(event, data)
    plugin_obj["on_" .. event](data)
end

local function run_after_timers()
    for _, fn in ipairs(timers.after) do fn() end
end

local function play_track(artist, title, album, duration)
    fire("track.change", { artist = artist, title = title, album = album, duration = duration })
    fire("playback.state", { status = "playing", artist = artist, title = title,
                             album = album, duration = duration, position = 5 })
end

local function reset(responder)
    http_calls = {}
    messages = {}
    store_data = {}
    json_bodies = {}
    timers.after = {}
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
check(#timers.every == 1, "registered queue flush timer")

print("== now playing ==")
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return nil, 500
end)
play_track("Blur", "Song 2", "Blur", 201)
expect_http_count(1, "one http call on play")
local call = last_call()
check(call.method == "POST", "playing_now is a POST")
check(call.url == "https://api.listenbrainz.org/1/submit-listens?return_msid=true",
    "playing_now URL with return_msid=true")
check(call.opts.json.listen_type == "playing_now", "listen_type == playing_now")
check(call.opts.json.payload[1].track_metadata.artist_name == "Blur", "artist_name set")
check(call.opts.json.payload[1].track_metadata.track_name == "Song 2", "track_name set")
check(call.opts.json.payload[1].track_metadata.release_name == "Blur", "release_name set")
check(call.opts.json.payload[1].track_metadata.additional_info.submission_client == "cliamp-listenbrainz",
    "submission_client set")
check(call.opts.json.payload[1].track_metadata.additional_info.duration_ms == 201000,
    "duration_ms set")
check(call.opts.headers.Authorization == "Token TEST-TOKEN", "Authorization header set")
-- duplicate playback.state events for the same track must not resubmit
fire("playback.state", { status = "playing", artist = "Blur", title = "Song 2",
                         duration = 201, position = 10 })
expect_http_count(1, "no duplicate playing_now for same track")

print("== now playing kept on pause, cleared once on stop ==")
reset(function(method, url, opts)
    if url:find("playing-now/delete", 1, true) then return ok_response() end
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return nil, 500
end)
play_track("Blur", "Song 2", "Blur", 201)
expect_http_count(1, "play submits playing_now")
-- pausing keeps the badge: no delete, and no resubmit on resume
fire("playback.state", { status = "paused", position = 30 })
expect_http_count(1, "pause does not clear playing now")
fire("playback.state", { status = "playing", artist = "Blur", title = "Song 2",
                         duration = 201, position = 31 })
expect_http_count(1, "resume after pause does not resubmit (badge kept)")
-- stopping clears once
fire("playback.state", { status = "stopped", position = 32 })
expect_http_count(2, "stop clears playing now")
call = last_call()
check(call.method == "POST" and call.url:find("playing-now/delete", 1, true), "delete endpoint used")
check(call.opts.json.client == "cliamp-listenbrainz", "delete scoped to our client")
-- repeated stopped events must not re-fire the delete
fire("playback.state", { status = "stopped", position = 33 })
expect_http_count(2, "repeated stop events dedupe the delete")
-- next track resubmits
play_track("Radiohead", "Karma Police", "OK Computer", 264)
expect_http_count(3, "next track resubmits playing_now")

print("== playing_now failure sets backoff; plays are skipped while throttled ==")
reset(function()
    return nil, 429
end)
play_track("Blur", "Song 2", "Blur", 201)
expect_http_count(1, "playing_now attempted once")
check(store_data.backoff_until ~= nil, "playing_now failure schedules backoff")
play_track("Radiohead", "Karma Police", "OK Computer", 264)
expect_http_count(1, "playing_now skipped during backoff")

print("== delete failure sets backoff; subsequent stops are skipped ==")
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return nil, 429
end)
play_track("Blur", "Song 2", "Blur", 201)
fire("playback.state", { status = "stopped", position = 30 })
expect_http_count(2, "stop attempts delete once")
check(store_data.backoff_until ~= nil, "delete failure schedules backoff")
fire("playback.state", { status = "playing", artist = "Blur", title = "Song 2",
                         duration = 201, position = 31 })
expect_http_count(2, "playing_now also skipped while backoff active")

print("== raised http errors must not crash the handler ==")
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    error("context deadline exceeded")  -- simulate cliamp's hook-timeout abort
end)
play_track("Blur", "Song 2", "Blur", 201)
fire("playback.state", { status = "stopped", position = 30 })
check(true, "handler survived a raised http error (pcall caught it)")
check(store_data.backoff_until ~= nil, "aborted delete still schedules backoff")
-- plugin still functional afterwards: clear backoff, play again, playing_now resubmits
store_data.backoff_until = 0
play_track("Blur", "Song 2", "Blur", 201)
expect_http_count(3, "plugin keeps working after the raised error")

print("== scrobble ==")
reset(function(method, url, opts)
    if url:find("listen-count", 1, true) then
        local body = '{"payload":{"count":1234}}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
play_track("Blur", "Song 2", "Blur", 201)
fire("track.scrobble", { artist = "Blur", title = "Song 2", album = "Blur",
                         duration = 201, played_secs = 150 })
expect_http_count(2, "scrobble submits one listen (after playing_now)")
call = last_call()
check(call.method == "POST" and call.url == "https://api.listenbrainz.org/1/submit-listens",
    "scrobble URL")
check(call.opts.json.listen_type == "single", "scrobble listen_type == single")
local track = call.opts.json.payload[1]
check(track.listened_at ~= nil and math.abs(track.listened_at - (os.time() - 150)) <= 1,
    "listened_at points at track start")
check(track.track_metadata.additional_info.duration_ms == 201000, "duration_ms in additional_info")
check(track.track_metadata.additional_info.media_player == "cliamp", "media_player in additional_info")
local has_primary = false
for _, m in ipairs(messages) do
    if m:find("Scrobble Sent: Blur - Song 2", 1, true) and m:find("Listen #1") then has_primary = true end
end
check(has_primary, "scrobble success message shown")
run_after_timers()
expect_http_count(3, "stats message triggers listen-count fetch")
call = last_call()
check(call.method == "GET" and call.url:find("listen-count", 1, true), "listen-count endpoint queried")
local has_stats = false
for _, m in ipairs(messages) do if m:find("Total: 1,234", 1, true) then has_stats = true end end
check(has_stats, "stats message shows formatted total")
check(store_data.counts["Blur|Song 2"] == 1, "local listen count incremented")
-- second scrobble of same track must be blocked by has_scrobbled_current
fire("track.scrobble", { artist = "Blur", title = "Song 2", album = "Blur",
                         duration = 201, played_secs = 200 })
expect_http_count(3, "no double scrobble for same track")

print("== playback.state fallback scrobble ==")
reset(function() return ok_response() end)
play_track("Nirvana", "Smells Like Teen Spirit", "Nevermind", 301)
-- near the end without a track.scrobble event: fallback should scrobble
fire("playback.state", { status = "playing", artist = "Nirvana", title = "Smells Like Teen Spirit",
                         duration = 301, position = 300 })
expect_http_count(2, "fallback scrobble fires near track end")
call = last_call()
check(call.opts.json.listen_type == "single" and call.opts.json.payload[1].track_metadata.track_name
    == "Smells Like Teen Spirit", "fallback scrobble payload correct")

print("== love (cached msid) ==")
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
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
play_track("Blur", "Song 2", "Blur", 201)
expect_http_count(1, "playing_now submitted (caches msid)")
bindings["*"]()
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
check(http_calls[#http_calls].opts.json.score == 0, "second toggle sends score 0")

print("== love via metadata lookup (no cached msid) ==")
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
play_track("Blur", "Song 2", "Blur", 201)
bindings["*"]()
expect_http_count(4, "love falls back to metadata lookup")
local love_mbid = nil
for _, c in ipairs(http_calls) do
    if c.method == "POST" and c.url:find("feedback/recording-feedback", 1, true) then love_mbid = c end
end
check(love_mbid ~= nil, "feedback POST found")
check(love_mbid.opts.json.recording_mbid == "mbid-987", "feedback uses lookup mbid")

print("== pin ==")
reset(function(method, url, opts)
    if url:find("pins/current", 1, true) then
        local body = '{"pinned_recording":{"recording_msid":"other-msid"}}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
play_track("Blur", "Song 2", "Blur", 201)
bindings["#"]()
expect_http_count(3, "pin queries current pin then posts")
call = last_call()
check(call.method == "POST" and call.url:find("/pin", 1, true), "pin POSTs /pin")
check(call.opts.json.recording_msid == "msid-abc123", "pin body has recording_msid")
local pinned_msg = false
for _, m in ipairs(messages) do if m:find("Pinned", 1, true) then pinned_msg = true end end
check(pinned_msg, "pin message shown")
-- toggle: currently pinned == our track -> unpin
reset(function(method, url, opts)
    if url:find("pins/current", 1, true) then
        local body = '{"pinned_recording":{"recording_msid":"msid-abc123"}}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
play_track("Blur", "Song 2", "Blur", 201)
bindings["#"]()
expect_http_count(3, "pin toggle queries then acts")
call = last_call()
check(call.method == "POST" and call.url:find("/unpin", 1, true), "same-track pin toggle POSTs /unpin")

print("== pin requires username ==")
plugin_cfg.username = nil
load_plugin()
reset(function(method, url, opts)
    if url:find("return_msid=true", 1, true) then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
play_track("Blur", "Song 2", "Blur", 201)
bindings["#"]()
expect_http_count(1, "pin blocked without username")
local pin_req = false
for _, m in ipairs(messages) do if m:find("Set username", 1, true) then pin_req = true end end
check(pin_req, "pin without username explains config")
plugin_cfg.username = "testuser"

print("== rate limiting + queue ==")
reset(function() return nil, 429 end)
play_track("Radiohead", "Karma Police", "OK Computer", 264)
fire("track.scrobble", { artist = "Radiohead", title = "Karma Police",
                         duration = 264, played_secs = 200 })
check(#store_data.pending == 1, "failed scrobble is queued")
check(store_data.backoff_until ~= nil, "backoff scheduled on 429")
local queued_msg = false
for _, m in ipairs(messages) do if m:find("queued", 1, true) then queued_msg = true end end
check(queued_msg, "queue message shown")
-- flush must not run while backoff is active
reset(function() return ok_response() end)
store_data.pending = { { listened_at = 1, track_metadata = { artist_name = "R", track_name = "K" } } }
store_data.backoff_until = os.time() + 99999
store_data.backoff_attempts = 1
timers.every[1]()
check(#store_data.pending == 1, "flush skipped during backoff")
-- clear backoff, flush succeeds
store_data.backoff_until = 0
timers.every[1]()
check(#store_data.pending == 0, "queued listen flushed after backoff")
local flushed = false
for _, m in ipairs(messages) do if m:find("Queued scrobble", 1, true) then flushed = true end end
check(flushed, "flush confirmation message shown")

print("== modes ==")
load_plugin()
reset(function() return nil, 500 end)
bindings["&"]()  -- normal -> silent
bindings["&"]()  -- silent -> off
play_track("X", "Y", "", 100)
fire("track.scrobble", { artist = "X", title = "Y", duration = 100, played_secs = 80 })
expect_http_count(0, "no API calls in off mode")
bindings["&"]()  -- off -> normal
play_track("X", "Y", "", 100)
fire("track.scrobble", { artist = "X", title = "Y", duration = 100, played_secs = 80 })
expect_http_count(2, "API calls resume in normal mode (playing_now + scrobble)")

print("== no token ==")
plugin_cfg.token = nil
load_plugin()
reset(function() return nil, 500 end)
play_track("X", "Y", "", 100)
fire("track.scrobble", { artist = "X", title = "Y", duration = 100, played_secs = 80 })
expect_http_count(0, "no API calls without token")
local test_out = commands.test()
check(test_out:find("no token", 1, true), "test command reports missing token")
plugin_cfg.token = "TEST-TOKEN"

print("== status + test commands ==")
load_plugin()
reset(function()
    if http_calls[#http_calls] and http_calls[#http_calls].url:find("return_msid=true") then
        local body = '{"status":"ok","recording_msid":"msid-abc123"}'
        json_bodies[body] = decode_json(body)
        return body, 200
    end
    return ok_response()
end)
play_track("Blur", "Song 2", "Blur", 201)
local status_out = commands.status()
check(type(status_out) == "string" and status_out:find("token: configured", 1, true),
    "status command reports token")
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
