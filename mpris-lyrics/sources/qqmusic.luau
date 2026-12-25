--!nonstrict
-- QQ Music: search + lyric.
-- Factory: takes the service context, returns fetchQQMusic(cacheKey, token, callback).

local text = require("../lib/text.luau")
local cleanText = text.cleanText
local SEARCH_CANDIDATE_LIMIT = text.SEARCH_CANDIDATE_LIMIT
local SCORE_EARLY_EXIT = text.SCORE_EARLY_EXIT
local makeTrackNorms = text.makeTrackNorms
local scoreTrackCandidate = text.scoreTrackCandidate
local http = require("./http.luau")
local httpGet = http.httpGet
local httpPost = http.httpPost
local httpOk = http.httpOk
local httpBody = http.httpBody

return function(ctx)
  local track = ctx.track
  local isStale = ctx.isStale
  local markFetchProgress = ctx.markFetchProgress
  local enqueueParseJob = ctx.enqueueParseJob
  local qrcAvailable = ctx.qrcAvailable

  -- Encrypted word-timed lyrics (hex). Calls back with nil when unavailable.
  local function fetchQrcHex(songMid, callback)
    local body = noctalia.json.encode({
      comm = { ct = 19, cv = 2201, format = "json" },
      req = {
        module = "music.musichallSong.PlayLyricInfo",
        method = "GetPlayLyricInfo",
        param = {
          songMid = songMid,
          crypt = 1,
          qrc = 1,
          qrc_t = 0,
          lrc_t = 0,
          trans = 0,
          trans_t = 0,
          roma = 0,
          roma_t = 0,
          type = 1,
        },
      },
    }) or "{}"
    httpPost("https://u.y.qq.com/cgi-bin/musicu.fcg", body, {
      "Accept: application/json",
      "Content-Type: application/json",
      "Referer: https://y.qq.com/",
      "User-Agent: Mozilla/5.0",
    }, function(res)
      markFetchProgress()
      local data = if httpOk(res) then noctalia.json.decode(httpBody(res)) else nil
      local info = type(data) == "table" and type(data.req) == "table" and data.req.data
      local hex = type(info) == "table" and tonumber(info.qrc) == 1 and info.lyric
      callback(if type(hex) == "string" and hex ~= "" then hex else nil)
    end)
  end

  local function fetchQQMusic(cacheKey, token, callback)
    local keyword = track.title
    if track.artist ~= "" and track.title ~= "" then
      keyword = `{track.artist} {track.title}`
    elseif track.artist ~= "" then
      keyword = track.artist
    end
    if keyword == "" then
      callback(nil)
      return
    end
    -- The "Lite" mobile search now answers 2001 (empty) to unsigned requests;
    -- the desktop method still works.
    local searchBody = noctalia.json.encode({
      comm = { ct = 19, cv = 1859, uin = "0" },
      req = {
        module = "music.search.SearchCgiService",
        method = "DoSearchForQQMusicDesktop",
        param = {
          query = keyword,
          search_type = 0,
          num_per_page = SEARCH_CANDIDATE_LIMIT,
          page_num = 1,
          grp = 1,
        },
      },
    }) or "{}"

    httpPost("https://u.y.qq.com/cgi-bin/musicu.fcg", searchBody, {
      "Accept: application/json",
      "Content-Type: application/json",
      "Referer: https://y.qq.com/",
      "User-Agent: Mozilla/5.0",
    }, function(res)
      if isStale(token, cacheKey) then
        callback(nil)
        return
      end
      markFetchProgress()
      if not httpOk(res) then
        callback(nil)
        return
      end
      local data = noctalia.json.decode(httpBody(res))
      if type(data) ~= "table" then
        callback(nil)
        return
      end
      local topCode = tonumber(data.code or 0)
      local reqCode = tonumber(data.req and data.req.code or 0)
      if topCode ~= 0 or reqCode ~= 0 then
        callback(nil)
        return
      end
      local songs = data.req and data.req.data and data.req.data.body and data.req.data.body.song and data.req.data.body.song.list
      if type(songs) ~= "table" or #songs == 0 then
        callback(nil)
        return
      end
      local norms = makeTrackNorms(track)
      local bestScore, bestMid = -1, ""
      local maxScan = math.min(#songs, SEARCH_CANDIDATE_LIMIT)
      for i = 1, maxScan do
        local song = songs[i]
        local artists = {}
        if type(song.singer) == "table" then
          for _, s in ipairs(song.singer) do
            table.insert(artists, cleanText(s and s.name))
          end
        end
        local durationMs = (tonumber(song.interval) or 0) * 1000
        local score = scoreTrackCandidate(
          norms,
          cleanText(song.songname or song.name or song.title),
          artists,
          cleanText(song.albumname or (song.album and (song.album.name or song.album.title))),
          durationMs
        )
        if score > bestScore then
          bestScore = score
          bestMid = cleanText(song.mid)
          if bestScore >= SCORE_EARLY_EXIT then
            break
          end
        end
      end
      if bestMid == "" or bestScore < 100 then
        callback(nil)
        return
      end
      local lyricUrl = "https://i.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?"
        .. table.concat({
          `songmid={noctalia.string.urlEncode(bestMid)}`,
          "g_tk=5381",
          "format=json",
          "inCharset=utf8",
          "outCharset=utf-8",
          "nobase64=1",
        }, "&")
      httpGet(lyricUrl, {
        "Accept: application/json",
        "Referer: https://y.qq.com",
      }, function(res2)
        if isStale(token, cacheKey) then
          callback(nil)
          return
        end
        markFetchProgress()
        if not httpOk(res2) then
          callback(nil)
          return
        end
        local payload = noctalia.json.decode(httpBody(res2))
        if type(payload) ~= "table" then
          callback(nil)
          return
        end
        local code = tonumber(payload.code or 0)
        local retcode = tonumber(payload.retcode or 0)
        local subcode = tonumber(payload.subcode or 0)
        if code ~= 0 or retcode ~= 0 or subcode ~= 0 then
          callback(nil)
          return
        end
        local trans = tostring(payload.trans or "")
        local roma = tostring(payload.roma or "")
        -- Some responses base64-encode when nobase64 is ignored; a body without a
        -- timestamp tag is useless for a timed merge, so drop it.
        if not string.find(trans, "%[%d") then
          trans = ""
        end
        if not string.find(roma, "%[%d") then
          roma = ""
        end
        local job = {
          token = token,
          cacheKey = cacheKey,
          lrc = tostring(payload.lyric or ""),
          tlyric = trans,
          romalrc = roma,
          finish = callback,
        }
        if not qrcAvailable() then
          enqueueParseJob(job)
          return
        end
        -- Word timing (QRC) is an upgrade on top of the LRC above: any failure
        -- here still delivers the LRC.
        fetchQrcHex(bestMid, function(hex)
          if isStale(token, cacheKey) then
            return
          end
          job.qrcHex = hex
          enqueueParseJob(job)
        end)
      end)
    end)
  end

  return fetchQQMusic
end
