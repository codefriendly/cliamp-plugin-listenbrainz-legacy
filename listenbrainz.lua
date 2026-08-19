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
    version = "1.0.2",
    description = "Scrobbles the current track to ListenBrainz",
    permissions = { "keymap" },
})

local token = p:config("token")
local username = p:config("username")

local API_URL = "https://api.listenbrainz.org/1"
local CLIENT_NAME = "cliamp-listenbrainz"
local PLUGIN_VERSION = "1.0.2"

local message_duration = 10
local queue_timer = nil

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

-- Track identity tracked across events. cliamp events carry slightly
-- different field shapes (properties vs functions, various casings), so we
-- normalize them here and use this as the single source of truth.
local current_track_artist = nil
local current_track_title = nil
local current_track_album = nil

-- Now-playing bookkeeping: one playing_now submission per track, plus the
-- recording_msid returned by the server (used for love feedback / pinning).
local now_playing_key = nil
local current_msid = nil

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

local function decode(body)
    if not body or body == "" then return nil end
    local ok, data = pcall(cliamp.json.decode, body)
    if ok then return data end
    return nil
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

-- Submit a batch of listens as listen_type "single".
-- Returns true on success, "rate_limited", or false.
local function submit_listens(payload)
    local body, status = lb_post("/submit-listens", {
        listen_type = "single",
        payload = payload,
    })

    if tostring(status) == "200" then
        cliamp.store.set("backoff_attempts", 0)
        return true
    end

    if tostring(status) == "429" then
        set_backoff()
        cliamp.log.warn("ListenBrainz rate limited (429); backing off")
        return "rate_limited"
    end

    if tostring(status) == "401" then
        cliamp.log.error("ListenBrainz rejected the token (401). Check token in [plugins.listenbrainz]")
        return false
    end

    cliamp.log.warn("ListenBrainz submit failed: status=" .. tostring(status)
        .. " body=" .. tostring(body))
    return false
end

-- Flush queued listens that failed earlier (offline / rate limited).
local function flush_queue()
    if not enabled() then return end
    if not token then return end
    if backoff_active() then return end

    local pending = queue_get()
    if #pending == 0 then return end

    -- Send at most 20 listens per request.
    local batch = {}
    local n = math.min(#pending, 20)
    for i = 1, n do
        table.insert(batch, pending[i])
    end

    local result = submit_listens(batch)
    if result == true then
        for i = 1, n do
            table.remove(pending, 1)
        end
        queue_set(pending)
        if n == 1 then
            lb_message("Queued scrobble submitted to ListenBrainz", message_duration)
        else
            lb_message(n .. " queued scrobbles submitted to ListenBrainz", message_duration)
        end
    elseif result == "rate_limited" then
        -- backoff already set; try again later
    else
        set_backoff()
    end
end

-- Scrobble the current track. `played_secs` is how long the track has been
-- playing, so the listen timestamp points at the actual start of the track.
local function do_scrobble(track, played_secs)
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

    -- Try immediately; queue on any failure so nothing is lost.
    local result = submit_listens({ listen })
    if result == true then
        session_scrobbles = session_scrobbles + 1
        local n = count_listen(artist, title)
        local times_suffix = n == 1 and " listen" or " listens"
        lb_message(
            "Scrobble Sent: " .. artist .. " - " .. title
            .. " [Listen #" .. format_number(n) .. times_suffix .. "]",
            message_duration
        )

        -- Secondary stats message with the account's total listen count.
        if username and username ~= "" then
            cliamp.timer.after(message_duration, function()
                local body, status = lb_get("/user/" .. urlencode(username) .. "/listen-count")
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
        return true
    end

    if result == "rate_limited" then
        queue_push(listen)
        lb_message("[ListenBrainz] Rate limited — scrobble queued", message_duration)
    else
        queue_push(listen)
        lb_message("[ListenBrainz] Unable to scrobble now — queued for retry", message_duration)
    end
    return false
end

-----------------------------------------------------------------------------
-- Now playing
-----------------------------------------------------------------------------

local function submit_now_playing(artist, title, album, duration_secs)
    if not enabled() then return end
    if not token then return end
    if not artist or not title or artist == "" or title == "" then return end
    -- Skip while rate limited; the next play event retries after backoff.
    if backoff_active() then return end

    -- return_msid=true gives us the recording_msid for love feedback/pinning.
    local body, status = lb_post("/submit-listens?return_msid=true", {
        listen_type = "playing_now",
        payload = {
            { track_metadata = build_track_metadata(artist, title, album, duration_secs) },
        },
    })

    if tostring(status) == "200" then
        local data = decode(body)
        if data and data.recording_msid then
            current_msid = data.recording_msid
        end
        now_playing_key = track_key(artist, title)
    else
        -- Any failure backs off so repeated play events don't hammer a
        -- throttled or strained server (a hung request would otherwise
        -- abort the hook via cliamp's 5s callback deadline).
        set_backoff()
        cliamp.log.debug("playing_now submission failed: status=" .. tostring(status))
    end
end

local function clear_now_playing()
    if not enabled() then return end
    if not token then return end
    -- Only clear once per now-playing session: cliamp fires playback.state
    -- on every change (pause, stop, seek, volume), and each one must not
    -- re-fire the delete request.
    if not now_playing_key then return end
    -- Skip while rate limited so we don't hammer a throttled endpoint.
    if backoff_active() then return end

    -- Only clear if the current playing_now was submitted by this plugin.
    local body, status = lb_post("/playing-now/delete", { client = CLIENT_NAME })
    if tostring(status) == "200" then
        -- cleared
    elseif tostring(status) == "404" then
        cliamp.log.debug("no playing_now from " .. CLIENT_NAME .. " to clear")
    else
        -- Any failure (429, 5xx, or a hang that aborted the request) backs
        -- off so we don't keep retrying against a throttled or strained
        -- server — a hung request would abort the hook via cliamp's 5s
        -- callback deadline.
        set_backoff()
        cliamp.log.warn("playing-now/delete failed (status=" .. tostring(status) .. "); backing off")
    end
end

-----------------------------------------------------------------------------
-- Love / hate feedback
-----------------------------------------------------------------------------

-- Resolve a recording identifier for the current track: prefer the msid we
-- got from the playing_now submission, otherwise look it up by name.
local function resolve_recording_id()
    if current_msid then return "recording_msid", current_msid end

    local artist, title = get_current_meta()
    if title == "" then return nil, nil end

    local body, status = lb_get("/metadata/lookup/?recording_name=" .. urlencode(title)
        .. "&artist_name=" .. urlencode(artist))
    if tostring(status) == "200" then
        local data = decode(body)
        if data then
            if data.recording_mbid then
                return "recording_mbid", data.recording_mbid
            end
            if data.recording_msid then
                return "recording_msid", data.recording_msid
            end
        end
    end
    return nil, nil
end

-- Query the current feedback score for a recording (-1, 0 or 1), or nil
-- when it can't be determined.
local function get_feedback_score(id_type, id)
    if not username or username == "" then return nil end

    local param = id_type == "recording_mbid" and "recording_mbids" or "recording_msids"
    local body, status = lb_get("/feedback/user/" .. urlencode(username)
        .. "/get-feedback-for-recordings?" .. param .. "=" .. urlencode(id))
    if tostring(status) == "200" then
        local data = decode(body)
        if data and data.feedback then
            for _, item in ipairs(data.feedback) do
                local match = id_type == "recording_mbid"
                    and item.recording_mbid == id or item.recording_msid == id
                if match then
                    return tonumber(item.score) or 0
                end
            end
        end
    end
    return nil
end

local function set_feedback(id_type, id, score)
    local body = { score = score }
    body[id_type] = id
    local resp, status = lb_post("/feedback/recording-feedback", body)
    return tostring(status) == "200"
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

    local id_type, id = resolve_recording_id()
    if not id then
        lb_message("[ListenBrainz] Couldn't identify this recording (no MBID match)", message_duration)
        return
    end

    local score = get_feedback_score(id_type, id)
    if score == nil then
        -- No username configured (or query failed): fall back to local state.
        local loved = cliamp.store.get("loved") or {}
        score = loved[id] and 1 or 0
    end

    local new_score = (score == 1) and 0 or 1
    if set_feedback(id_type, id, new_score) then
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

    local id_type, id = resolve_recording_id()
    if not id then
        lb_message("[ListenBrainz] Couldn't identify this recording (no MBID match)", message_duration)
        return
    end

    -- What is currently pinned?
    local body, status = lb_get("/user/" .. urlencode(username) .. "/pins/current")
    local pinned_msid, pinned_mbid = nil, nil
    if tostring(status) == "200" then
        local data = decode(body)
        if data and data.pinned_recording then
            pinned_msid = data.pinned_recording.recording_msid
            pinned_mbid = data.pinned_recording.recording_mbid
        end
    end

    -- If the currently pinned recording is this track, unpin it; otherwise pin it.
    local is_pinned = (id_type == "recording_msid" and pinned_msid == id)
        or (id_type == "recording_mbid" and pinned_mbid == id)
    if is_pinned then
        local _, pstatus = lb_post("/unpin", {})
        if tostring(pstatus) == "200" then
            lb_message("Unpinned: " .. artist .. " - " .. title, message_duration)
        else
            cliamp.log.warn("ListenBrainz unpin failed: status=" .. tostring(pstatus))
            lb_message("[ListenBrainz] Unable to unpin now", message_duration)
        end
    else
        local pin_body = {}
        pin_body[id_type] = id
        local _, pstatus = lb_post("/pin", pin_body)
        if tostring(pstatus) == "200" then
            lb_message("📌 Pinned: " .. artist .. " - " .. title, message_duration)
        else
            cliamp.log.warn("ListenBrainz pin failed: status=" .. tostring(pstatus))
            lb_message("[ListenBrainz] Unable to pin now", message_duration)
        end
    end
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
end)

p:on("track.change", function(track)
    has_scrobbled_current = false
    current_track_artist, current_track_title, current_track_album = normalize_track_meta(track)
    -- A new track invalidates the now-playing + msid state.
    now_playing_key = nil
    current_msid = nil
end)

p:on("playback.state", function(data)
    if not enabled() then return end
    if not token then return end

    -- Use event data when it carries track info, otherwise our tracked state.
    local ev_artist, ev_title = normalize_track_meta(data)
    if ev_artist ~= "" then current_track_artist = ev_artist end
    if ev_title ~= "" then current_track_title = ev_title end

    local artist, title, album = get_current_meta()
    local duration = tonumber(get(data.duration) or get(cliamp.player.duration) or 0) or 0
    local position = tonumber(get(data.position) or get(cliamp.player.position) or 0) or 0

    if data.status == "playing" then
        -- Now playing: one submission per track, on the first playing event.
        local key = track_key(artist, title)
        if key ~= now_playing_key and title ~= "" then
            submit_now_playing(artist, title, album, duration)
        end

        -- Fallback scrobble for sources where track.scrobble never fires:
        -- scrobble once we're near the end (or past 30s for short clips).
        if not has_scrobbled_current then
            local threshold = duration >= 30 and (duration - 1.5) or 30
            if position >= threshold then
                if do_scrobble(data, position) then
                    has_scrobbled_current = true
                end
            end
        end
    elseif data.status == "stopped" then
        -- Pausing keeps the "now playing" badge (the listen is still
        -- current); stopping clears it. Clearing on pause would fire an
        -- extra HTTP call on every pause and is exactly what used to
        -- trigger hook timeouts, so we deliberately skip it.
        clear_now_playing()
        now_playing_key = nil
    end
end)

-- Primary scrobble path: cliamp fires this at >= 50% played or >= 4 minutes,
-- which matches ListenBrainz's own listen criteria.
p:on("track.scrobble", function(track)
    if not enabled() then return end
    if not token then return end

    if has_scrobbled_current then return end

    local played_secs = tonumber(track.played_secs) or 0
    local threshold = 30
    local duration = tonumber(get(track.duration) or 0) or 0
    if duration >= 30 then
        threshold = math.min(duration / 2, 240)
    end

    if played_secs >= threshold then
        if do_scrobble(track, played_secs) then
            has_scrobbled_current = true
        end
    end
end)

p:on("app.quit", function()
    if queue_timer then
        cliamp.timer.cancel(queue_timer)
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
    submit_now_playing(artist, title, "", 0)
    if now_playing_key == track_key(artist, title) then
        return "OK: playing_now accepted by ListenBrainz (token valid)"
    end
    return "FAILED: check token and network, then check ~/.config/cliamp/plugins.log"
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

-----------------------------------------------------------------------------
-- Background queue flush
-----------------------------------------------------------------------------

queue_timer = cliamp.timer.every(60.0, function()
    flush_queue()
end)
