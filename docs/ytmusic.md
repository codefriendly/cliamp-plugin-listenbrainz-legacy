# cliamp + YouTube Music — setup notes (2026-08)

Personal notes from trying to enable YouTube Music in cliamp v1.63.2. Outcome:
**abandoned for now** — playback works, playlist login doesn't, and the setup
cost is high. Spotify / Qobuz are being evaluated as alternatives (see the
comparison at the bottom). Webview YT Music remains the fallback.

## Status

| Capability | Works? | Notes |
|---|---|---|
| Play public tracks (search, URL playback) | ✅ | yt-dlp anonymous playback works out of the box |
| Age-gated / private / uploaded tracks | ✅ | Once cookies are configured (see below) |
| **Login / browse your playlists** | ❌ | Requires a Google Cloud OAuth client — see "The login problem" |

## What works

### Playback (yt-dlp)

`yt-dlp 2026.07.04` is installed and YouTube playback works anonymously.
Age-gated and uploaded content works once cookies are wired up.

### Cookies from Firefox (verified working)

Logged into YouTube in Firefox (`mnlsxuis.default-release` profile, live under
a profile-sync-daemon overlay at `~/.config/mozilla/firefox/`). yt-dlp
extracts the session without any extra packages — no keyring, no
`secretstorage`, no `cryptography`:

```bash
yt-dlp --cookies-from-browser firefox --skip-download -o /dev/null \
  "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
# → Extracted 65 cookies from firefox (SID, SSID, APISID, SAPISID,
#   HSID, LOGIN_INFO, __Secure-1PAPISID, __Secure-3PAPISID, PREF present)
```

Config (already in `~/.config/cliamp/config.toml`):

```toml
[ytmusic]
enabled = true
cookies_from  = "firefox"
```

Plain `"firefox"` works despite the non-standard profile location — yt-dlp
discovers `~/.config/mozilla/firefox` on its own.

### Vivaldi cookies (worked, but more fragile — not used)

Diagnosed and proven, then abandoned in favor of Firefox:

- The system Python lacks the `secretstorage` module → yt-dlp cannot read the
  cookie key from gnome-keyring (`WARNING: cannot decrypt v11 cookies: no key
  found`). Fix: `sudo pacman -S python-secretstorage`.
- Even with it, yt-dlp maps `vivaldi` → looks for a keyring item labeled
  "Chrome Safe Storage", but Vivaldi stores its key as "Chromium Safe
  Storage"; keyring auto-detection also picks BASICTEXT. Workaround:

  ```toml
  cookies_from = "chromium+gnomekeyring:~/.config/vivaldi"
  ```

  This extracted 357 cookies (incl. all session cookies). Firefox is simpler,
  so this path is parked.

## The login problem (why "nothing happens")

Browsing playlists uses the **YouTube Data API v3, which is strictly OAuth**.
Cookies never power the login — they only affect yt-dlp playback.

The "built-in credentials" option is **dead in v1.63.2**: neither the official
release binary nor the pacman `cliamp-bin` build embeds any fallback OAuth
client (0 `googleusercontent.com` strings in both; `FallbackCredentials()`
returns empty). At startup cliamp prints
`YouTube: no credentials available (configure client_id/client_secret in
config.toml)` to stderr (hidden inside the TUI) and **never registers the
YouTube/YouTube Music providers** — hence "nothing happens".

### The fix, if revisited

1. [console.cloud.google.com](https://console.cloud.google.com) → new project
2. Enable **YouTube Data API v3**
3. OAuth consent screen → External → scope
   `https://www.googleapis.com/auth/youtube.readonly` → add your Google
   account as a **test user** (required while app is in Testing status)
4. Credentials → OAuth client ID → **Desktop app**
5. Config:

   ```toml
   [ytmusic]
   enabled = true
   cookies_from  = "firefox"
   client_id     = "xxxx.apps.googleusercontent.com"
   client_secret = "xxxx"
   ```

6. Restart cliamp → provider browser → **YouTube Music** → `Enter` → approve
   in the browser (callback: `http://127.0.0.1:19873/callback`).
   Credentials cache to `~/.config/cliamp/ytmusic_credentials.json` — delete
   to re-auth.

## Alternatives comparison

From cliamp's own docs ([spotify.md](https://github.com/bjarneo/cliamp/blob/master/docs/spotify.md),
[qobuz.md](https://github.com/bjarneo/cliamp/blob/master/docs/qobuz.md)):

| | YouTube Music | Spotify | Qobuz |
|---|---|---|---|
| Subscription needed | No (free tier works) | **Spotify Premium** | **Qobuz subscription** |
| Developer registration | Google Cloud project: API enable + consent screen + test users + client ID **and secret** | One `client_id` from the Spotify developer dashboard (no secret, no consent screen) | **None** — cliamp scrapes credentials automatically |
| Built-in fallback creds | Broken in v1.63.2 (empty pool) | ✅ Shared `client_id` available | ✅ Automatic |
| Search caveat | — | Apps in Development Mode (post 2024-11-27) can't hit catalog search (`Ctrl+F`); library/playlists/OAuth still work | ✅ Full search |
| Extras for restricted content | Cookies required (Firefox session, works) | Playback auth is separate (built-in identity) | Signed URLs handled automatically |

**Verdict:** Qobuz is by far the least friction (zero registration, just a
subscription). Spotify is moderate (Premium + one `client_id`; the built-in
client even covers basic use). YouTube Music has the highest setup cost of the
three, which matches the user experience here.

## Tried & abandoned paths (for the record)

- `cliamp setup` → YT Music "built-in credentials": silently produces
  `enabled = true` with no usable credentials.
- `cliamp setup` → custom mode with `cookies_from = "vivaldi"`: cookie
  extraction failed (keyring), and even with cookies the login still requires
  OAuth.
- `sudo pacman -S python-secretstorage` (would fix Vivaldi path): not run —
  sudo unavailable inside the sandbox; Firefox made it unnecessary.
