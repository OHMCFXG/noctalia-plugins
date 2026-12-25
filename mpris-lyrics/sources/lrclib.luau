--!nonstrict
-- LRCLib: search, pick the best record, hand bodies to the sliced parser.
-- Factory: takes the service context, returns fetchLrcLib(cacheKey, token, callback).

local text = require("../lib/text.luau")
local cleanText = text.cleanText
local normalizeText = text.normalizeText
local scoreTextMatch = text.scoreTextMatch
local SEARCH_CANDIDATE_LIMIT = text.SEARCH_CANDIDATE_LIMIT
local SCORE_EARLY_EXIT = text.SCORE_EARLY_EXIT
local makeTrackNorms = text.makeTrackNorms
local nonEmptyText = text.nonEmptyText
local http = require("./http.luau")
local httpGet = http.httpGet
local httpOk = http.httpOk
local httpBody = http.httpBody

return function(ctx)
  local track = ctx.track
  local isStale = ctx.isStale
  local markFetchProgress = ctx.markFetchProgress
  local enqueueParseJob = ctx.enqueueParseJob

  local function selectBestLrcLibRecord(track, records)
    if type(records) ~= "table" or #records == 0 then
      return nil
    end
    local norms = makeTrackNorms(track)
    local duration = math.max(0, math.floor(tonumber(track.duration) or 0))
    local bestRecord, bestScore = nil, -1e9
    local maxScan = math.min(#records, SEARCH_CANDIDATE_LIMIT)

    for i = 1, maxScan do
      local record = records[i]
      if type(record) == "table" then
        local title = normalizeText(record.trackName or record.track_name or record.name)
        local artist = normalizeText(record.artistName or record.artist_name or record.artist)
        local album = normalizeText(record.albumName or record.album_name or record.album)
        local recordDuration = math.max(0, math.floor(tonumber(record.duration or record.length or record.trackLength) or 0))
        -- Presence only — do not cleanText full lyric bodies while scoring.
        local hasSynced = nonEmptyText(record.syncedLyrics or record.synced_lyrics)
        local hasPlain = nonEmptyText(record.plainLyrics or record.plain_lyrics or record.lyrics)
        local score = 0
        if hasSynced then
          score += 120
        elseif hasPlain then
          score += 40
        end
        score += scoreTextMatch(norms.title, title, 100, 55)
        score += scoreTextMatch(norms.artist, artist, 70, 35)
        score += scoreTextMatch(norms.album, album, 20, 10)
        if duration > 0 and recordDuration > 0 then
          local diff = math.abs(duration - recordDuration)
          if diff == 0 then
            score += 35
          else
            score += math.max(0, 35 - math.min(35, diff))
          end
        end
        if score > bestScore then
          bestScore = score
          bestRecord = record
          if bestScore >= SCORE_EARLY_EXIT + 120 then
            -- synced bonus + title/artist/duration strong match
            break
          end
        end
      end
    end
    return bestRecord
  end

  -- Pull the raw lyric bodies out of an LRCLib record. Deliberately does not parse:
  -- the caller hands these to the sliced parser so no http callback tokenizes LRC.
  local function recordLyricTexts(record)
    if type(record) ~= "table" then
      return "", ""
    end
    local synced = tostring(record.syncedLyrics or record.synced_lyrics or "")
    local plain = tostring(record.plainLyrics or record.plain_lyrics or record.lyrics or "")
    if not nonEmptyText(synced) then
      synced = ""
    end
    if not nonEmptyText(plain) then
      plain = ""
    end
    return synced, plain
  end

  -- Attach a timed secondary LRC track onto primary entries by nearest timestamp.
  -- Both sides are time-sorted → two-pointer O(n+m) instead of O(n*m). A missing
  -- field counts as empty, so entries need no pre-initialisation pass (and
  -- currentLineField() tolerates nil too).
  local function fetchLrcLib(cacheKey, token, callback)
    local title = track.title
    local artist = track.artist
    local album = track.album
    local duration = track.duration
    if title == "" and artist == "" then
      callback(nil)
      return
    end

    local params = {
      track_name = title,
      artist_name = artist,
    }
    if album ~= "" then
      params.album_name = album
    end
    if duration > 0 then
      params.duration = tostring(duration)
    end
    local parts = {}
    for k, v in pairs(params) do
      if cleanText(v) ~= "" then
        table.insert(parts, `{noctalia.string.urlEncode(k)}={noctalia.string.urlEncode(tostring(v))}`)
      end
    end
    local exactUrl = "https://lrclib.net/api/get?" .. table.concat(parts, "&")

    httpGet(exactUrl, { "Accept: application/json" }, function(res)
      if isStale(token, cacheKey) then
        callback(nil)
        return
      end
      markFetchProgress()

      -- LRCLib has no translation/romanization tracks, so only lrc/plain are set.
      local function deliver(synced, plain)
        if synced == "" and plain == "" then
          callback(nil)
          return
        end
        enqueueParseJob({
          token = token,
          cacheKey = cacheKey,
          lrc = synced,
          plain = plain,
          finish = callback,
        })
      end

      local exactSynced, exactPlain = "", ""
      if httpOk(res) then
        exactSynced, exactPlain = recordLyricTexts(noctalia.json.decode(httpBody(res)))
        -- A synced hit on /api/get is authoritative; no need to also search.
        if exactSynced ~= "" then
          deliver(exactSynced, exactPlain)
          return
        end
      end

      local searchParams = {}
      if title ~= "" then
        searchParams.track_name = title
      end
      if artist ~= "" then
        searchParams.artist_name = artist
      end
      if album ~= "" then
        searchParams.album_name = album
      end
      local sp = {}
      for k, v in pairs(searchParams) do
        table.insert(sp, `{noctalia.string.urlEncode(k)}={noctalia.string.urlEncode(tostring(v))}`)
      end

      if #sp == 0 then
        deliver(exactSynced, exactPlain)
        return
      end

      local searchUrl = "https://lrclib.net/api/search?" .. table.concat(sp, "&")
      httpGet(searchUrl, { "Accept: application/json" }, function(res2)
        if isStale(token, cacheKey) then
          callback(nil)
          return
        end
        markFetchProgress()
        if httpOk(res2) then
          local data = noctalia.json.decode(httpBody(res2))
          if type(data) == "table" then
            local synced, plain = recordLyricTexts(selectBestLrcLibRecord(track, data))
            if synced ~= "" or plain ~= "" then
              deliver(synced, plain)
              return
            end
          end
        end
        deliver(exactSynced, exactPlain)
      end)
    end)
  end

  return fetchLrcLib
end
