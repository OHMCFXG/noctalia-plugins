--!nonstrict
-- NetEase Music: weapi (openssl subprocess) search + lyric.
-- Factory: takes the service context, returns fetchNetease(cacheKey, token, callback).

local text = require("../lib/text.luau")
local cleanText = text.cleanText
local SEARCH_CANDIDATE_LIMIT = text.SEARCH_CANDIDATE_LIMIT
local SCORE_EARLY_EXIT = text.SCORE_EARLY_EXIT
local makeTrackNorms = text.makeTrackNorms
local scoreTrackCandidate = text.scoreTrackCandidate
local player_meta = require("../lib/player_meta.luau")
local shellQuote = player_meta.shellQuote
local http = require("./http.luau")
local httpGet = http.httpGet
local httpPost = http.httpPost
local httpOk = http.httpOk
local httpBody = http.httpBody

local function shellQuote(value)
  return "'" .. tostring(value):gsub("'", "'\"'\"'") .. "'"
end

return function(ctx)
  local track = ctx.track
  local isStale = ctx.isStale
  local markFetchProgress = ctx.markFetchProgress
  local enqueueParseJob = ctx.enqueueParseJob

  -- openssl finishes in milliseconds; this only guards against a hung process.
  local ENCRYPT_TIMEOUT_MS = 7000
  local WEAPI_PRESET_KEY_HEX = "30436f4a556d365179773857386a7564"
  local WEAPI_IV_HEX = "30313032303330343035303630373038"
  local WEAPI_PUBKEY = table.concat({
    "-----BEGIN PUBLIC KEY-----",
    "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB",
    "-----END PUBLIC KEY-----",
  }, "\n")

  local BASE62 = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  math.randomseed(os.time() + (os.clock() * 1e6) // 1)

  local function randomSecret()
    local secret = {}
    for _ = 1, 16 do
      local idx = math.random(1, #BASE62)
      table.insert(secret, BASE62:sub(idx, idx))
    end
    return table.concat(secret)
  end

  local function asciiHex(value)
    local out = {}
    for i = 1, #value do
      table.insert(out, string.format("%02x", string.byte(value, i)))
    end
    return table.concat(out)
  end

  local function reverseString(value)
    return string.reverse(value)
  end

  local function buildNeteaseEncryptCommand(payload)
    local secretText = randomSecret()
    local payloadText = noctalia.json.encode(payload) or "{}"
    local secretHex = asciiHex(secretText)
    local reversedSecret = reverseString(secretText)
    local zeroByteCount = 128 - #secretText
    local script = table.concat({
      "set -eu",
      "payload=" .. shellQuote(payloadText),
      "secret_hex=" .. shellQuote(secretHex),
      "reversed_secret=" .. shellQuote(reversedSecret),
      'tmp_pub=$(mktemp)',
      "trap 'rm -f \"$tmp_pub\"' EXIT HUP INT TERM",
      "cat > \"$tmp_pub\" <<'NETEASE_PUBKEY'",
      WEAPI_PUBKEY,
      "NETEASE_PUBKEY",
      "first=$(printf %s \"$payload\" | openssl enc -aes-128-cbc -K "
        .. WEAPI_PRESET_KEY_HEX
        .. " -iv "
        .. WEAPI_IV_HEX
        .. " -base64 -A | tr -d '=')",
      "second=$(printf %s \"$first\" | openssl enc -aes-128-cbc -K \"$secret_hex\" -iv "
        .. WEAPI_IV_HEX
        .. " -base64 -A | tr -d '=')",
      "enc_sec_key=$({ dd if=/dev/zero bs=1 count="
        .. tostring(zeroByteCount)
        .. ' 2>/dev/null; printf %s "$reversed_secret"; } | openssl pkeyutl -encrypt -pubin -inkey "$tmp_pub" -pkeyopt rsa_padding_mode:none | od -An -tx1 -v | tr -d \' \\n\')',
      "printf '{\\\"params\\\":\\\"%s\\\",\\\"encSecKey\\\":\\\"%s\\\"}\\n' \"$second\" \"$enc_sec_key\"",
    }, "\n")
    return `sh -c {shellQuote(script)}`
  end

  local function parseNeteaseEncryptStdout(text)
    local decoded = noctalia.json.decode(noctalia.string.trim(tostring(text or "")))
    if type(decoded) ~= "table" then
      return nil
    end
    local params = tostring(decoded.params or "")
    local encSecKey = tostring(decoded.encSecKey or "")
    if params == "" or not string.match(encSecKey, "^[0-9a-f]+$") or #encSecKey ~= 256 then
      return nil
    end
    return { params = params, encSecKey = encSecKey }
  end

  local function neteaseWeApi(url, payload, cacheKey, token, callback)
    if not noctalia.commandExists("openssl") then
      callback(false, nil, "openssl missing")
      return
    end
    local cmd = buildNeteaseEncryptCommand(payload)
    local accepted = noctalia.runAsync(cmd, function(result)
      if isStale(token, cacheKey) then
        callback(false, nil, "stale")
        return
      end
      markFetchProgress()
      if not result or result.exitCode ~= 0 then
        callback(false, nil, (result and result.stderr) or "encrypt failed")
        return
      end
      local form = parseNeteaseEncryptStdout(result.stdout)
      if not form then
        callback(false, nil, "invalid encrypt output")
        return
      end
      local body = `params={noctalia.string.urlEncode(form.params)}&encSecKey={noctalia.string.urlEncode(form.encSecKey)}`
      httpPost(url, body, {
        "Content-Type: application/x-www-form-urlencoded",
        "Accept: application/json",
        "Referer: https://music.163.com/",
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 11_1_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/88.0.4324.87 Safari/537.36",
      }, function(res)
        if isStale(token, cacheKey) then
          callback(false, nil, "stale")
          return
        end
        markFetchProgress()
        if not httpOk(res) then
          callback(false, nil, `http {type(res) == "table" and res.status or "?"}`)
          return
        end
        local data = noctalia.json.decode(httpBody(res))
        callback(true, data, "")
      end)
    end, ENCRYPT_TIMEOUT_MS)
    if not accepted then
      callback(false, nil, "runAsync rejected")
    end
  end

  local function fetchNetease(cacheKey, token, callback)
    local keyword = track.title
    if track.artist ~= "" and track.title ~= "" then
      keyword = `{track.title} {track.artist}`
    elseif track.artist ~= "" then
      keyword = track.artist
    end
    if keyword == "" then
      callback(nil)
      return
    end
    neteaseWeApi("https://music.163.com/weapi/cloudsearch/pc", {
      s = keyword,
      type = 1,
      offset = 0,
      total = true,
      limit = SEARCH_CANDIDATE_LIMIT,
    }, cacheKey, token, function(ok, data)
      if not ok or type(data) ~= "table" then
        callback(nil)
        return
      end
      if tonumber(data.code or 200) ~= 200 then
        callback(nil)
        return
      end
      local songs = data.result and data.result.songs
      if type(songs) ~= "table" or #songs == 0 then
        callback(nil)
        return
      end
      local norms = makeTrackNorms(track)
      local bestScore, bestId = -1, ""
      local maxScan = math.min(#songs, SEARCH_CANDIDATE_LIMIT)
      for i = 1, maxScan do
        local song = songs[i]
        local artists = {}
        if type(song.ar) == "table" then
          for _, ar in ipairs(song.ar) do
            table.insert(artists, cleanText(ar and ar.name))
          end
        end
        local score = scoreTrackCandidate(
          norms,
          cleanText(song.name),
          artists,
          cleanText(song.al and song.al.name),
          tonumber(song.dt) or 0
        )
        if score > bestScore then
          bestScore = score
          bestId = cleanText(song.id)
          if bestScore >= SCORE_EARLY_EXIT then
            break
          end
        end
      end
      if bestId == "" or bestScore < 100 then
        callback(nil)
        return
      end
      -- Lyrics need no weapi: a plain GET on /api/song/lyric/v1 returns lrc,
      -- tlyric, romalrc and, when the song has one, the word-timed yrc.
      local url = `https://music.163.com/api/song/lyric/v1?id={bestId}&lv=-1&tv=-1&rv=-1&yv=-1`
      httpGet(url, {
        "Accept: application/json",
        "Referer: https://music.163.com/",
        "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 11_1_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/88.0.4324.87 Safari/537.36",
      }, function(res)
        if isStale(token, cacheKey) then
          return
        end
        markFetchProgress()
        local lyricData = if httpOk(res) then noctalia.json.decode(httpBody(res)) else nil
        if type(lyricData) ~= "table" or tonumber(lyricData.code or 200) ~= 200 then
          callback(nil)
          return
        end
        enqueueParseJob({
          token = token,
          cacheKey = cacheKey,
          words = tostring(lyricData.yrc and lyricData.yrc.lyric or ""),
          lrc = tostring(lyricData.lrc and lyricData.lrc.lyric or ""),
          tlyric = tostring(lyricData.tlyric and lyricData.tlyric.lyric or ""),
          romalrc = tostring(lyricData.romalrc and lyricData.romalrc.lyric or ""),
          finish = callback,
        })
      end)
    end)
  end

  return fetchNetease
end
