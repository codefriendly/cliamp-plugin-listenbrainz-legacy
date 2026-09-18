-- listenbrainz.lua — Scrobble cliamp playback to ListenBrainz.
--
-- https://listenbrainz.org/ — free and open-source scrobbling, powered by
-- the MusicBrainz database. Unlike Last.fm, ListenBrainz needs no API key
-- or session key: a single personal API token is enough.
--
-- Configuration (~/.config/cliamp/config.toml):
--
--   [plugins.listenbrainz]
--   token    = "your-listenbrainz-api-token"   -- required, from https://listenbrainz.org/settings/
--   username = "your-musicbrainz-username"     -- optional, enables stats + pinning
--
-- Keybindings (main view only):
--   *  love / unlove the current track
--   #  pin / unpin the current track
--   &  cycle mode: normal -> silent -> off
--
-- Commands (run from a shell while cliamp is running):
--   cliamp plugins call listenbrainz status
--   cliamp plugins call listenbrainz test

local p = plugin.register({
    name = "listenbrainz",
    type = "hook",
    version = "1.0.4",
    description = "Scrobbles the current track to ListenBrainz",
    permissions = { "keymap", "exec" },
})

local token = p:config("token")
local username = p:config("username")

local API_URL = "https://api.listenbrainz.org/1"
local CLIENT_NAME = "cliamp-listenbrainz"
local PLUGIN_VERSION = "1.0.4"

local message_duration = 10

-- ListenBrainz modes:
-- normal = everything works, messages shown
-- silent = everything works, no messages except the mode toggle message
-- off    = no messages, no scrobbling, no API calls
local MODE_NORMAL = "normal"
local MODE_SILENT = "silent"
local MODE_OFF = "off"

local lb_mode = MODE_NORMAL

local has_scrobbled_current = false
local session_scrobbles = 0

-- Live radio keeps one playlist track while ICY metadata changes underneath
-- it. Track each broadcast song separately so transitions can finalize the
-- previous listen using the stream's cumulative playback position.
local stream_track = nil
local STREAM_SCROBBLE_THRESHOLD = 30

-- Track identity tracked across events. cliamp events carry slightly
-- different field shapes (properties vs functions, various casings), so we
-- normalize them here and use this as the single source of truth.
local current_track_artist = nil
local current_track_title = nil
local current_track_album = nil

-----------------------------------------------------------------------------
-- Helpers
-----------------------------------------------------------------------------

local function enabled()
    return lb_mode ~= MODE_OFF
end

local function silent()
    return lb_mode == MODE_SILENT
end

local function lb_message(msg, duration)
    if enabled() and not silent() then
        cliamp.message(msg, duration or message_duration)
    end
end

-- Safely handle properties vs functions.
local function get(val)
    if type(val) == "function" then return val() end
    return val
end

local function trim(s)
    if not s then return "" end
    return tostring(s):match("^%s*(.-)%s*$") or ""
end

local function urlencode(str)
    if not str then return "" end
    str = tostring(str)
    str = string.gsub(str, "([^%w%.%- ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return string.gsub(str, " ", "+")
end

local function format_number(num)
    if type(num) ~= "number" then return tostring(num) end
    local str = tostring(num)
    local formatted = str:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    if formatted:sub(1, 1) == "," then formatted = formatted:sub(2) end
    return formatted
end

-- Normalize a track table (event payload or cliamp.track) into
-- artist, title, album strings.
local function normalize_track_meta(track)
    if not track then return "", "", "" end

    local function field(...)
        for i = 1, select("#", ...) do
            local v = track[select(i, ...)]
            if v ~= nil then
                local s = trim(get(v))
                if s ~= "" then return s end
            end
        end
        return ""
    end

    local artist = field("artist", "Artist", "artist_name", "ArtistName")
    local title = field("title", "Title", "track", "Track", "track_name", "TrackName")
    local album = field("album", "Album", "release_name", "ReleaseName")
    return artist, title, album
end

-- Current track identity: prefer what the events told us, fall back to
-- cliamp.track.
local function get_current_meta()
    local artist = (current_track_artist and current_track_artist ~= "")
        and current_track_artist or trim(cliamp.track.artist())
    local title = (current_track_title and current_track_title ~= "")
        and current_track_title or trim(cliamp.track.title())
    local album = (current_track_album and current_track_album ~= "")
        and current_track_album or trim(cliamp.track.album())
    return artist, title, album
end

local function track_key(artist, title)
    return (artist or "") .. "|" .. (title or "")
end

-----------------------------------------------------------------------------
-- HTTP
-----------------------------------------------------------------------------

local function auth_headers()
    return {
        ["Content-Type"] = "application/json",
        Authorization = "Token " .. (token or ""),
    }
end

-- Returns body, status. On network errors status is an error string, so
-- always compare with tostring(status) == "200". Wrapped in pcall so a
-- raised error (e.g. cliamp's 5s hook/http timeout aborting the callback)
-- can never crash the plugin: it becomes a logged warning instead.
local function lb_get(path)
    if not enabled() then return nil, "disabled" end
    local ok, body, status = pcall(cliamp.http.get, API_URL .. path, { headers = auth_headers() })
    if not ok then
        cliamp.log.warn("http get error: " .. tostring(body))
        return nil, body
    end
    return body, status
end

local function lb_post(path, body)
    if not enabled() then return nil, "disabled" end
    local ok, res, status = pcall(cliamp.http.post, API_URL .. path, { json = body, headers = auth_headers() })
    if not ok then
        cliamp.log.warn("http post error: " .. tostring(res))
        return nil, res
    end
    return res, status
end

-----------------------------------------------------------------------------
-- Async HTTP via cliamp.exec + curl
--
-- Event hooks and the background flush run under cliamp's 5s per-callback
-- deadline, and gopher-lua only checks that deadline BETWEEN bytecode
-- instructions — after a blocking cliamp.http call returns. A slow API
-- (ListenBrainz has been serving multi-second responses for months) can
-- therefore abort ANY hook that blocks on the network, no matter how well
-- the error would be handled if it returned.
--
-- The fix: run HTTP in a child process via cliamp.exec. exec.run returns
-- immediately (no VM blocking), and its on_exit/on_stdout callbacks are NOT
-- subject to the 5s deadline, so the plugin can parse responses and update
-- state with unbounded time. curl bounds each request with --max-time.
-----------------------------------------------------------------------------

local exec_ready = nil  -- nil = untested, true = curl usable, false = degraded

local function exec_run_curl(args, on_done)
    if exec_ready == false then
        on_done(nil, "exec unavailable")
        return
    end

    local lines = {}
    local handle, err = cliamp.exec.run("curl", args, {
        on_stdout = function(line)
            table.insert(lines, line)
        end,
        on_stderr = function(line)
            cliamp.log.debug("curl stderr: " .. tostring(line))
        end,
        on_exit = function(code)
            local body = table.concat(lines, "\n")
            if code == 0 then
                -- The -w marker gives us the HTTP status appended to the body.
                local marker = body:match("\n__LBSTATUS__(%d+)%s*$")
                if marker then
                    body = body:gsub("\n__LBSTATUS__%d+%s*$", "")
                    on_done(body, tonumber(marker))
                else
                    on_done(body, 200)
                end
            else
                on_done(nil, "curl_error_" .. tostring(code))
            end
        end,
        timeout = 20,
    })

    if not handle then
        exec_ready = false
        cliamp.log.error("listenbrainz: curl unavailable via cliamp.exec ("
            .. tostring(err)
            .. ") — add 'curl' to [plugins] allowed_binaries in config.toml "
            .. "and restart; scrobbles will buffer until then")
        on_done(nil, "exec unavailable")
    end
end

-- Async GET. on_done(body, status); status is a number or an error string.
local function http_get_async(path, on_done)
    if not enabled() then on_done(nil, "disabled") return end
    exec_run_curl({
        "-sS",
        "--max-time", "15",
        "--max-filesize", "1048576",
        "-w", "\\n__LBSTATUS__%{http_code}",
        "-H", "Authorization: Token " .. (token or ""),
        API_URL .. path,
    }, on_done)
end

-- Async POST (JSON body). on_done(body, status).
local function http_post_async(path, body, on_done)
    if not enabled() then on_done(nil, "disabled") return end
    exec_run_curl({
        "-sS",
        "--max-time", "15",
        "--max-filesize", "1048576",
        "-w", "\\n__LBSTATUS__%{http_code}",
        "-X", "POST",
        "-H", "Content-Type: application/json",
        "-H", "Authorization: Token " .. (token or ""),
        "-d", cliamp.json.encode(body),
        API_URL .. path,
    }, on_done)
end

local function decode(body)
    if not body or body == "" then return nil end
    local ok, data = pcall(cliamp.json.decode, body)
    if ok then return data end
    return nil
end

-- Keep API errors useful but bounded and single-line in plugins.log.
local function error_body(body)
    local text = trim(body):gsub("[%c]+", " ")
    if #text > 500 then text = text:sub(1, 500) .. "..." end
    return text ~= "" and (" body=" .. text) or ""
end

-----------------------------------------------------------------------------
-- Track metadata for ListenBrainz
-----------------------------------------------------------------------------

local function build_track_metadata(artist, title, album, duration_secs)
    local additional_info = {
        submission_client = CLIENT_NAME,
        submission_client_version = PLUGIN_VERSION,
        media_player = "cliamp",
    }
    if duration_secs and duration_secs > 0 then
        additional_info.duration_ms = math.floor(duration_secs * 1000)
    end

    local meta = {
        artist_name = artist,
        track_name = title,
        additional_info = additional_info,
    }
    if album and album ~= "" then
        meta.release_name = album
    end
    return meta
end

-----------------------------------------------------------------------------
-- Persistent store helpers (offline scrobble queue + local listen counts)
-----------------------------------------------------------------------------

local function queue_get()
    return cliamp.store.get("pending") or {}
end

local function queue_set(list)
    cliamp.store.set("pending", list)
end

local function queue_push(listen)
    local pending = queue_get()
    table.insert(pending, listen)
    queue_set(pending)
end

local function count_listen(artist, title)
    local counts = cliamp.store.get("counts") or {}
    local key = track_key(artist, title)
    counts[key] = (counts[key] or 0) + 1
    cliamp.store.set("counts", counts)
    return counts[key]
end

-- Exponential backoff honoring ListenBrainz rate limits (429 responses).
local function set_backoff(seconds)
    local attempts = cliamp.store.get("backoff_attempts") or 0
    attempts = attempts + 1
    local delay = math.min(120, 5 * (2 ^ (attempts - 1)))
    if seconds then delay = seconds end
    cliamp.store.set("backoff_until", os.time() + delay)
    cliamp.store.set("backoff_attempts", attempts)
    return delay
end

local function backoff_active()
    return os.time() < (cliamp.store.get("backoff_until") or 0)
end

-----------------------------------------------------------------------------
-- Submission
-----------------------------------------------------------------------------

-- Queue a listen for the background flush. Never performs HTTP, so event
-- hooks can't hit cliamp's 5s callback deadline. `played_secs` is how long
-- the track has been playing, so the timestamp points at the actual start.
local function queue_scrobble(track, played_secs)
    if not enabled() then return false end
    if not token then return false end

    local artist, title, album = normalize_track_meta(track)
    if title == "" then
        cliamp.log.debug("skipping scrobble: no track title")
        return false
    end
    if artist == "" then artist = "Unknown Artist" end

    local duration = tonumber(get(track.duration) or get(cliamp.player.duration) or 0) or 0
    played_secs = tonumber(played_secs) or 0

    local listen = {
        listened_at = os.time() - math.floor(played_secs),
        track_metadata = build_track_metadata(artist, title, album, duration),
    }
    queue_push(listen)
    return true
end

local function stream_elapsed(position)
    if not stream_track then return 0 end
    position = tonumber(position)
    if position and position > stream_track.start_position then
        return position - stream_track.start_position
    end
    -- A station change can reset the player position before track.change is
    -- emitted. Wall time is a conservative fallback for that transition.
    return math.max(0, os.time() - stream_track.started_at)
end

local function finish_stream_track(position)
    if not stream_track or stream_track.scrobbled then return end
    local played_secs = stream_elapsed(position)
    if played_secs < STREAM_SCROBBLE_THRESHOLD then return end
    if queue_scrobble(stream_track, played_secs) then
        stream_track.scrobbled = true
    end
end

local function start_stream_track(artist, title, album, position)
    stream_track = {
        artist = artist,
        title = title,
        album = album,
        duration = 0,
        start_position = tonumber(position) or 0,
        started_at = os.time(),
        scrobbled = false,
    }
end

-- Record the now-playing intent (latest wins). No HTTP here.
local request_flush  -- assigned below once the worker is defined
local now_playing_intent_id = 0

local function set_now_playing_intent(artist, title, album, duration_secs)
    if not enabled() then return end
    if not token then return end
    if not artist or not title or artist == "" or title == "" then return end
    local key = track_key(artist, title)
    local clear_pending = cliamp.store.get("pending_clear_now_playing")
    if clear_pending then
        -- Playback resumed or advanced before the queued clear ran.
        cliamp.store.delete("pending_clear_now_playing")
    elseif key == (cliamp.store.get("last_now_playing_key") or "") then
        return
    end
    local pending = cliamp.store.get("pending_now_playing")
    if pending and pending.key == key then return end
    now_playing_intent_id = now_playing_intent_id + 1
    cliamp.store.set("pending_now_playing", {
        id = now_playing_intent_id,
        key = key,
        artist = artist,
        title = title,
        album = album,
        duration = duration_secs,
    })
    request_flush(0.1)
end

-- Queue a "clear now playing" for the background flush. No HTTP here.
local function set_clear_intent()
    if not enabled() then return end
    if not token then return end
    -- Do not submit a stale pending track immediately after clearing it.
    cliamp.store.delete("pending_now_playing")
    cliamp.store.set("pending_clear_now_playing", true)
    request_flush(0.1)
end

-- Send one batch of queued scrobbles (async). on_done() fires when the
-- cycle is complete; failures stay queued and back off.
local function fetch_stats_message()
    if not username or username == "" then return end
    http_get_async("/user/" .. urlencode(username) .. "/listen-count", function(body, status)
        local total = "?"
        if tostring(status) == "200" then
            local data = decode(body)
            if data and data.payload and data.payload.count then
                total = format_number(data.payload.count)
            end
        end
        lb_message(
            "[Total: " .. total .. " | Session: " .. format_number(session_scrobbles) .. "]",
            message_duration
        )
    end)
end

-----------------------------------------------------------------------------


local function flush_scrobbles(on_done)
    local pending = queue_get()
    if #pending == 0 then on_done() return end

    -- Send at most 20 listens per request.
    local batch = {}
    local n = math.min(#pending, 20)
    for i = 1, n do
        table.insert(batch, pending[i])
    end

    http_post_async("/submit-listens", {
        -- ListenBrainz permits exactly one payload item for "single";
        -- use "import" when flushing a buffered batch.
        listen_type = n == 1 and "single" or "import",
        payload = batch,
    }, function(body, status)
        local s = tostring(status)
        if s == "200" then
            cliamp.store.set("backoff_attempts", 0)
            for i = 1, n do
                table.remove(pending, 1)
            end
            queue_set(pending)

            if n == 1 then
                local tm = batch[1].track_metadata
                session_scrobbles = session_scrobbles + 1
                local c = count_listen(tm.artist_name, tm.track_name)
                lb_message(
                    "Scrobble Sent: " .. tm.artist_name .. " - " .. tm.track_name
                    .. " [Listen #" .. format_number(c) .. (c == 1 and " listen" or " listens") .. "]",
                    message_duration
                )
            else
                for i = 1, n do
                    local tm = batch[i].track_metadata
                    session_scrobbles = session_scrobbles + 1
                    count_listen(tm.artist_name, tm.track_name)
                end
                lb_message(n .. " scrobbles sent to ListenBrainz", message_duration)
            end
            fetch_stats_message()
            on_done()
        elseif s == "429" then
            set_backoff()
            cliamp.log.warn("ListenBrainz rate limited (429); backing off")
            on_done()
        elseif s == "401" then
            cliamp.log.error("ListenBrainz rejected the token (401). Check token in [plugins.listenbrainz]")
            on_done()
        else
            set_backoff()
            cliamp.log.warn("ListenBrainz submit failed: status=" .. s .. error_body(body))
            on_done()
        end
    end)
end
-- Background flush worker
-----------------------------------------------------------------------------

-- Send buffered now-playing intents: a pending clear (stop), then the latest
-- "now playing" (play). Async; on_done() fires when the cycle is complete.
local function flush_now_playing(on_done)
    local function send_now_playing()
        local pending = cliamp.store.get("pending_now_playing")
        if not pending then
            on_done()
            return
        end
        if pending.key == (cliamp.store.get("last_now_playing_key") or "") then
            cliamp.store.delete("pending_now_playing")
            on_done()
            return
        end
        -- return_msid=true gives us the recording_msid for love/pinning.
        http_post_async("/submit-listens?return_msid=true", {
            listen_type = "playing_now",
            payload = {
                { track_metadata = build_track_metadata(pending.artist, pending.title, pending.album, pending.duration) },
            },
        }, function(body, status)
            local s = tostring(status)
            if s == "200" then
                local data = decode(body)
                if data and data.recording_msid then
                    cliamp.store.set("msid_cache", {
                        key = pending.key,
                        msid = data.recording_msid,
                    })
                end
                cliamp.store.set("last_now_playing_key", pending.key)
                local latest = cliamp.store.get("pending_now_playing")
                if latest and latest.id == pending.id then
                    cliamp.store.delete("pending_now_playing")
                end
            else
                set_backoff()
                cliamp.log.debug("playing_now submission failed: status=" .. s .. error_body(body))
            end
            on_done()
        end)
    end

    if cliamp.store.get("pending_clear_now_playing") then
        local last_key = cliamp.store.get("last_now_playing_key")
        if not last_key then
            cliamp.store.delete("pending_clear_now_playing")
            send_now_playing()
            return
        end
        http_post_async("/playing-now/delete", { client = CLIENT_NAME }, function(body, status)
            local s = tostring(status)
            if s == "200" or s == "404" then
                -- Cleared (or nothing of ours to clear): drop the intent.
                cliamp.store.delete("pending_clear_now_playing")
                cliamp.store.delete("last_now_playing_key")
                cliamp.store.delete("msid_cache")
            else
                set_backoff()
                cliamp.log.warn("playing-now/delete failed (status=" .. s .. "); backing off")
            end
            send_now_playing()
        end)
    else
        send_now_playing()
    end
end

-- Background worker. All plugin HTTP happens asynchronously in curl
-- subprocesses, so neither event hooks nor this timer callback can ever be
-- aborted by cliamp's 5s deadline — even when the API is slow. The next
-- flush is scheduled FIRST so the chain always survives.
local flush_timer = nil
local flushing = false
local flush_requested = false
local flush  -- forward declaration; flush() schedules the next run

local function schedule_flush(delay)
    if flush_timer then
        cliamp.timer.cancel(flush_timer)
    end
    flush_timer = cliamp.timer.after(delay or 60.0, flush)
end

request_flush = function(delay)
    if flushing then
        flush_requested = true
        return
    end
    schedule_flush(delay)
end

flush = function()
    if not enabled() or not token then
        schedule_flush(60.0)
        return
    end
    if backoff_active() then
        schedule_flush(60.0)
        return
    end
    if flushing then
        flush_requested = true
        return
    end
    -- Always keep the chain alive.
    schedule_flush(60.0)

    flushing = true
    local function done()
        flushing = false
        if flush_requested then
            flush_requested = false
            schedule_flush(0.1)
        end
    end
    flush_scrobbles(function()
        flush_now_playing(done)
    end)
end


-----------------------------------------------------------------------------
-- Love / hate feedback
-----------------------------------------------------------------------------

-- Resolve a recording identifier for the current track, asynchronously:
-- prefer the msid cached from the last successful now-playing submission,
-- otherwise look it up by name. on_done(id_type, id) — both nil when the
-- recording can't be identified.
local function resolve_recording_id(on_done)
    -- Prefer the msid cached from the last successful now-playing submission.
    local cache = cliamp.store.get("msid_cache")
    if cache and cache.msid then
        local artist, title = get_current_meta()
        if cache.key == track_key(artist, title) then
            on_done("recording_msid", cache.msid)
            return
        end
    end

    local artist, title = get_current_meta()
    if title == "" then
        on_done(nil, nil)
        return
    end

    http_get_async("/metadata/lookup/?recording_name=" .. urlencode(title)
        .. "&artist_name=" .. urlencode(artist), function(body, status)
        if tostring(status) == "200" then
            local data = decode(body)
            if data then
                if data.recording_mbid then
                    on_done("recording_mbid", data.recording_mbid)
                    return
                end
                if data.recording_msid then
                    on_done("recording_msid", data.recording_msid)
                    return
                end
            end
        end
        on_done(nil, nil)
    end)
end

-- Query the current feedback score for a recording (-1, 0 or 1), or nil when
-- it can't be determined. Async.
local function get_feedback_score(id_type, id, on_done)
    if not username or username == "" then on_done(nil) return end

    local param = id_type == "recording_mbid" and "recording_mbids" or "recording_msids"
    http_get_async("/feedback/user/" .. urlencode(username)
        .. "/get-feedback-for-recordings?" .. param .. "=" .. urlencode(id),
        function(body, status)
        if tostring(status) == "200" then
            local data = decode(body)
            if data and data.feedback then
                for _, item in ipairs(data.feedback) do
                    local match = id_type == "recording_mbid"
                        and item.recording_mbid == id or item.recording_msid == id
                    if match then
                        on_done(tonumber(item.score) or 0)
                        return
                    end
                end
            end
        end
        on_done(nil)
    end)
end

-- Submit love/hate feedback. Async; on_done(ok).
local function set_feedback(id_type, id, score, on_done)
    local body = { score = score }
    body[id_type] = id
    http_post_async("/feedback/recording-feedback", body, function(body, status)
        on_done(tostring(status) == "200")
    end)
end

local function love_track()
    if not enabled() then return end
    if not token then
        lb_message("[ListenBrainz] Not configured — add token to [plugins.listenbrainz]", message_duration)
        return
    end

    local artist, title = get_current_meta()
    if title == "" then
        lb_message("[ListenBrainz] No track playing", message_duration)
        return
    end

    resolve_recording_id(function(id_type, id)
        if not id then
            lb_message("[ListenBrainz] Couldn't identify this recording (no MBID match)", message_duration)
            return
        end

        get_feedback_score(id_type, id, function(score)
            if score == nil then
                -- No username configured (or query failed): fall back to local state.
                local loved = cliamp.store.get("loved") or {}
                score = loved[id] and 1 or 0
            end

            local new_score = (score == 1) and 0 or 1
            set_feedback(id_type, id, new_score, function(ok)
                if ok then
                    if new_score == 1 then
                        lb_message("♥ Loved: " .. artist .. " - " .. title, message_duration)
                    else
                        lb_message("♡ Unloved: " .. artist .. " - " .. title, message_duration)
                    end
                    local loved = cliamp.store.get("loved") or {}
                    loved[id] = (new_score == 1)
                    cliamp.store.set("loved", loved)
                else
                    cliamp.log.warn("ListenBrainz feedback submission failed")
                    lb_message("[ListenBrainz] Unable to update love status now", message_duration)
                end
            end)
        end)
    end)
end

-----------------------------------------------------------------------------
-- Pinning (ListenBrainz-specific: a pinned track is shown on your profile)
-----------------------------------------------------------------------------

local function pin_track()
    if not enabled() then return end
    if not token then
        lb_message("[ListenBrainz] Not configured — add token to [plugins.listenbrainz]", message_duration)
        return
    end
    if not username or username == "" then
        lb_message("[ListenBrainz] Set username in [plugins.listenbrainz] to pin tracks", message_duration)
        return
    end

    local artist, title = get_current_meta()
    if title == "" then
        lb_message("[ListenBrainz] No track playing", message_duration)
        return
    end

    resolve_recording_id(function(id_type, id)
        if not id then
            lb_message("[ListenBrainz] Couldn't identify this recording (no MBID match)", message_duration)
            return
        end

        -- What is currently pinned?
        http_get_async("/user/" .. urlencode(username) .. "/pins/current", function(body, status)
            local pinned_msid, pinned_mbid = nil, nil
            if tostring(status) == "200" then
                local data = decode(body)
                if data and data.pinned_recording then
                    pinned_msid = data.pinned_recording.recording_msid
                    pinned_mbid = data.pinned_recording.recording_mbid
                end
            end

            -- If the currently pinned recording is this track, unpin; else pin.
            local is_pinned = (id_type == "recording_msid" and pinned_msid == id)
                or (id_type == "recording_mbid" and pinned_mbid == id)
            local path, pin_body
            if is_pinned then
                path = "/unpin"
                pin_body = {}
            else
                path = "/pin"
                pin_body = {}
                pin_body[id_type] = id
            end
            http_post_async(path, pin_body, function(body, pstatus)
                if tostring(pstatus) == "200" then
                    if is_pinned then
                        lb_message("Unpinned: " .. artist .. " - " .. title, message_duration)
                    else
                        lb_message("📌 Pinned: " .. artist .. " - " .. title, message_duration)
                    end
                else
                    cliamp.log.warn("ListenBrainz pin failed: status=" .. tostring(pstatus))
                    lb_message("[ListenBrainz] Unable to update pin now", message_duration)
                end
            end)
        end)
    end)
end

-----------------------------------------------------------------------------
-- Modes
-----------------------------------------------------------------------------

local function toggle_mode()
    if lb_mode == MODE_NORMAL then
        lb_mode = MODE_SILENT
        cliamp.message("ListenBrainz Silence Mode Activated", message_duration)
    elseif lb_mode == MODE_SILENT then
        lb_mode = MODE_OFF
        cliamp.message("ListenBrainz Privacy Mode Activated", message_duration)
    else
        lb_mode = MODE_NORMAL
        cliamp.message("ListenBrainz Normal Mode Activated", message_duration)
    end
end

-----------------------------------------------------------------------------
-- Events
-----------------------------------------------------------------------------

p:on("app.start", function()
    if not token then
        cliamp.log.warn("no token configured; add token to [plugins.listenbrainz] in config.toml")
        lb_message("[ListenBrainz] Not configured — add your token to [plugins.listenbrainz]", message_duration * 2)
    else
        cliamp.log.info("ready (token " .. (username and "and username" or "only") .. " configured)")
    end
    -- Verify curl is usable through cliamp.exec (needs the "exec" permission
    -- and curl in [plugins] allowed_binaries). If not, scrobbles buffer until
    -- it is fixed; the plugin never crashes either way.
    local handle, err = cliamp.exec.run("curl", { "--version" }, {
        on_exit = function(code)
            if code == 0 then
                exec_ready = true
                cliamp.log.info("curl via cliamp.exec ready")
            else
                exec_ready = false
                cliamp.log.error("listenbrainz: curl probe failed (code " .. tostring(code) .. ")")
            end
        end,
        timeout = 10,
    })
    if not handle then
        exec_ready = false
        cliamp.log.error("listenbrainz: curl unavailable via cliamp.exec ("
            .. tostring(err) .. ") — add 'curl' to [plugins] allowed_binaries in config.toml and restart")
    end
    -- Kick off the background flush; anything buffered (e.g. scrobbles from
    -- a previous session while the API was down) catches up here.
    schedule_flush(5.0)
end)

p:on("track.change", function(track)
    -- The new track may already have reset the player's position.
    finish_stream_track(nil)
    stream_track = nil
    has_scrobbled_current = false
    current_track_artist, current_track_title, current_track_album = normalize_track_meta(track)
end)

p:on("playback.state", function(data)
    if not enabled() then return end
    if not token then return end

    local duration = tonumber(get(data.duration) or get(cliamp.player.duration) or 0) or 0
    local position = tonumber(get(data.position) or get(cliamp.player.position) or 0) or 0
    local live_stream = data.stream == true and duration <= 0

    -- cliamp resolves ICY StreamTitle into artist/title on playback.state.
    -- A changed pair marks a new broadcast song even though the playlist
    -- track (the radio station) has not changed.
    local ev_artist, ev_title, ev_album = normalize_track_meta(data)
    if live_stream and ev_artist ~= "" and ev_title ~= "" then
        local key = track_key(ev_artist, ev_title)
        if not stream_track or stream_track.key ~= key then
            finish_stream_track(position)
            start_stream_track(ev_artist, ev_title, ev_album, position)
            stream_track.key = key
        end
    end

    -- Use event data when it carries track info, otherwise our tracked state.
    if ev_artist ~= "" then current_track_artist = ev_artist end
    if ev_title ~= "" then current_track_title = ev_title end
    if ev_album ~= "" then current_track_album = ev_album end

    local artist, title, album = get_current_meta()

    if data.status == "playing" then
        -- Now playing: buffer the intent; the background flush submits it.
        if title ~= "" then
            set_now_playing_intent(artist, title, album, duration)
        end

        -- Live streams are finalized when ICY metadata changes or playback
        -- stops. Other sources retain the fallback for missing scrobble events.
        if not live_stream and not has_scrobbled_current then
            local threshold = duration >= 30 and (duration - 1.5) or 30
            if position >= threshold then
                if queue_scrobble(data, position) then
                    has_scrobbled_current = true
                end
            end
        end
    elseif data.status == "stopped" then
        finish_stream_track(position)
        stream_track = nil
        -- Pausing keeps the "now playing" badge (the listen is still
        -- current); stopping clears it. Both are intents: no HTTP in hooks.
        set_clear_intent()
    end
end)

-- Primary scrobble path: cliamp fires this at >= 50% played or >= 4 minutes,
-- which matches ListenBrainz's own listen criteria.
p:on("track.scrobble", function(track)
    if not enabled() then return end
    if not token then return end

    local duration = tonumber(get(track.duration) or 0) or 0
    if track.stream == true and duration <= 0 and stream_track then
        -- The core event describes the station and uses cumulative playback
        -- time. ICY song transitions are handled by playback.state instead.
        return
    end
    if has_scrobbled_current then return end

    local played_secs = tonumber(track.played_secs) or 0
    local threshold = 30
    if duration >= 30 then
        threshold = math.min(duration / 2, 240)
    end

    if played_secs >= threshold then
        if queue_scrobble(track, played_secs) then
            has_scrobbled_current = true
        end
    end
end)

p:on("app.quit", function()
    -- Persist an eligible final radio song for the next startup flush.
    finish_stream_track(nil)
    stream_track = nil
    if flush_timer then
        cliamp.timer.cancel(flush_timer)
    end
end)

-----------------------------------------------------------------------------
-- Commands
-----------------------------------------------------------------------------

p:command("status", function()
    local lines = {
        "ListenBrainz plugin " .. PLUGIN_VERSION,
        "mode: " .. lb_mode,
        "token: " .. (token and "configured" or "MISSING"),
        "username: " .. (username and username or "(not set)"),
        "session scrobbles: " .. session_scrobbles,
        "queued: " .. #queue_get(),
    }
    local pending = cliamp.store.get("pending_now_playing")
    if pending then
        table.insert(lines, "now playing pending: " .. pending.artist .. " - " .. pending.title)
    end
    if backoff_active() then
        table.insert(lines, "backoff until: " .. tostring(cliamp.store.get("backoff_until")))
    end
    local artist, title = get_current_meta()
    if title ~= "" then
        table.insert(lines, "current: " .. artist .. " - " .. title)
    end
    return table.concat(lines, "\n")
end)

p:command("test", function()
    if not token then
        return "no token configured — add token to [plugins.listenbrainz]"
    end
    local artist, title = get_current_meta()
    if title == "" then
        return "no track playing — nothing to test"
    end
    -- Commands run under a 5-minute budget, so a direct synchronous call is
    -- safe here (unlike event hooks, which are capped at 5s).
    local body, status = lb_post("/submit-listens?return_msid=true", {
        listen_type = "playing_now",
        payload = {
            { track_metadata = build_track_metadata(artist, title, "", 0) },
        },
    })
    if tostring(status) == "200" then
        return "OK: playing_now accepted by ListenBrainz (token valid)"
    end
    return "FAILED: status=" .. tostring(status)
        .. " — check token and network, then check ~/.config/cliamp/plugins.log"
end)

-----------------------------------------------------------------------------
-- Keybindings
-----------------------------------------------------------------------------

local ok, reason = p:bind("*", "Love current track on ListenBrainz", function()
    love_track()
end)
if not ok then
    cliamp.log.warn("listenbrainz: failed to bind * - " .. tostring(reason))
end

local ok2, reason2 = p:bind("#", "Pin current track on ListenBrainz", function()
    pin_track()
end)
if not ok2 then
    cliamp.log.warn("listenbrainz: failed to bind # - " .. tostring(reason2))
end

local ok3, reason3 = p:bind("&", "Toggle ListenBrainz mode", function()
    toggle_mode()
end)
if not ok3 then
    cliamp.log.warn("listenbrainz: failed to bind & - " .. tostring(reason3))
end
