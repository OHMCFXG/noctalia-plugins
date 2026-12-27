--!nonstrict
-- MPRIS Lyrics — headless service.
-- Polls noctalia.mediaPlayer(), fetches synced lyrics from
-- NetEase / QQ Music / LRCLib, and publishes a snapshot for the bar widget.

noctalia.setUpdateInterval(100)

local text = require("./lib/text.luau")
local cleanText = text.cleanText
local formatTrack = text.formatTrack
local buildTrackKey = text.buildTrackKey
local lrc = require("./lib/lrc.luau")
local newLrcScan = lrc.newLrcScan
local stepLrcScan = lrc.stepLrcScan
local newYrcScan = lrc.newYrcScan
local stepYrcScan = lrc.stepYrcScan
local qrc = require("./lib/qrc.luau")
local finalizeLrcScan = lrc.finalizeLrcScan
local parsePlainLyrics = lrc.parsePlainLyrics
local findLineIndex = lrc.findLineIndex
local mergeTimedField = lrc.mergeTimedField
local player_meta = require("./lib/player_meta.luau")
local extractLyricsFromMetadataDict = player_meta.extractLyricsFromMetadataDict
local variantData = player_meta.variantData
local parseMetadataJson = player_meta.parseMetadataJson
local busctlMetadataCommand = player_meta.busctlMetadataCommand

-- ── Config ───────────────────────────────────────────────────────────────────

local function cfg(key)
  return noctalia.getConfig(key)
end

local function log(msg)
  noctalia.log(`mpris-lyrics: {msg}`)
end

local TICK_MS = 100 -- how often update() runs (line index + poll throttle)
local POS_POLL_MS = 400 -- position resync while playing with synced lyrics
local PAUSED_POS_POLL_MS = 1000 -- paused: catch seeks / player exit / background skips
local ACTIVE_POLL_MS = 200 -- noctalia.mediaPlayer(): in-process, cheap

-- Wall clock, 1ms resolution, no syscall-per-read file I/O. A clock step (NTP,
-- manual change) looks like a seek to syncPlayhead and is corrected by the next
-- confirmed player sample.
local nowMs = noctalia.nowMs

-- A fetch that shows no progress for this long is abandoned.
local LOADING_STALL_MS = 14000

-- Fingerprint of the settings that decide which player / lyrics get fetched.
-- lyricAdvanceMs is read live and needs no refetch.
local function lyricsConfigFingerprint()
  local list = cfg("playerFilterList")
  local listKey = ""
  if type(list) == "table" then
    local parts = {}
    for _, rule in ipairs(list) do
      table.insert(parts, tostring(rule))
    end
    listKey = table.concat(parts, "\n")
  end
  return table.concat({
    tostring(cfg("playerFilterMode") or ""),
    listKey,
    tostring(cfg("primaryLyricsSource") or ""),
    tostring(cfg("preferPlayerLyrics")),
  }, "|")
end


-- ── MPRIS via noctalia.mediaPlayer() ─────────────────────────────────────────
-- Same active player as dev.noctalia.Mpris GetActivePlayer (both read
-- MprisService::activePlayer()), but a synchronous in-process read instead of a
-- busctl subprocess. The host's position quirks (unprojected samples right after
-- a track change, 0 before the first authoritative sample) are identical, so
-- syncPlayhead keeps its defenses and the poll cadence is unchanged.

local function readActivePlayer()
  local p = noctalia.mediaPlayer()
  if type(p) ~= "table" then
    return { found = false }
  end
  local parts = {}
  if type(p.artists) == "table" then
    for _, a in ipairs(p.artists) do
      local name = cleanText(a)
      if name ~= "" then
        table.insert(parts, name)
      end
    end
  end
  local status = cleanText(p.status)
  return {
    found = true,
    busName = cleanText(p.busName),
    identity = cleanText(p.identity),
    desktopEntry = cleanText(p.desktopEntry),
    title = cleanText(p.title),
    artist = table.concat(parts, ", "),
    album = cleanText(p.album),
    positionMs = math.max(0, math.floor(tonumber(p.positionMs) or 0)),
    lengthMs = math.max(0, math.floor(tonumber(p.lengthMs) or 0)),
    isPlaying = status == "Playing",
  }
end

-- Note: tryPlayerEmbeddedLyrics lives below the service-state block — it reads
-- `track` / `fetchToken`, and Lua resolves those lexically at compile time.

-- ── Player filter ────────────────────────────────────────────────────────────

local function normalizeFilterList(list)
  local out, seen = {}, {}
  if type(list) ~= "table" then
    return out
  end
  for _, rule in ipairs(list) do
    local r = noctalia.string.trim(tostring(rule or ""))
    local key = r:lower()
    if r ~= "" and not seen[key] then
      seen[key] = true
      table.insert(out, r)
    end
  end
  return out
end

local function playerAllowed(identity, desktopEntry)
  local mode = cfg("playerFilterMode")
  if mode ~= "blacklist" and mode ~= "whitelist" then
    return true
  end
  local rules = normalizeFilterList(cfg("playerFilterList"))
  local id = identity:lower()
  local de = desktopEntry:lower()
  local matched = false
  for _, rule in ipairs(rules) do
    local needle = rule:lower()
    if (id ~= "" and string.find(id, needle, 1, true)) or (de ~= "" and string.find(de, needle, 1, true)) then
      matched = true
      break
    end
  end
  if mode == "blacklist" then
    return not matched
  end
  return matched
end

-- ── Service state ────────────────────────────────────────────────────────────

local fetchState = "idle"
local lyricsEntries = {}
local plainLyricsLines = {}
local currentLineIndex = -1
local currentLyricsSource = ""
local lyricRevision = 0
local lyricsCache = {}
local lyricsCacheOrder = {}
local CACHE_LIMIT = 50

local track = {
  title = "",
  artist = "",
  album = "",
  duration = 0,
  key = "",
  busName = "",
  identity = "",
  desktopEntry = "",
  isPlaying = false,
  hasPlayer = false,
  hasActiveTrack = false,
}

local playhead = {
  ready = false,
  baseMs = 0,
  capturedAt = 0,
  isPlaying = false,
  trackKey = "",
  candidate = nil, -- unconfirmed jump: { pos, at, isPlaying }
  trustNext = false, -- take the next sample as-is (after resume)
}

local fetchToken = 0
local pendingForceRefresh = false
local lastFetchScheduleAt = 0
local lastActivePollAt = 0
local lastPosPollAt = 0
local lastPublishedKey = ""
local loggedSourceKey = ""

local FALLBACK_ORDER = { "netease", "qqmusic", "lrclib" }

-- Fetch-stall bookkeeping. loadingSince tracks the last observed *progress*, not
-- the start of the fetch: sources are tried serially (netease → qqmusic → lrclib)
-- and NetEase alone chains openssl → http → openssl → http, so a legitimate run
-- can span tens of seconds. A total-elapsed watchdog would kill healthy fetches.
local loadingSince = 0
local retryKey = ""
local retryCount = 0
local MAX_FETCH_RETRIES = 1

-- Deferred LRC parsing. Set by the network callbacks, advanced by update().
local parseJob = nil
local PARSE_SLICE_TAGS = 128

-- Secondary LRC tracks merged onto the primary entries, in order. Each names the
-- job field holding the raw body and the per-entry field it populates.
local SECONDARY_TRACKS = {
  { source = "tlyric", field = "translation" },
  { source = "romalrc", field = "romanization" },
}

-- Assigned once scheduleLyricsRefresh / resetLyricsState exist.
local failLoading

-- Every async continuation belongs to one fetch of one track; both can be
-- superseded while it is in flight, so each entry point re-checks before acting.
local function isStale(token, cacheKey)
  return token ~= fetchToken or cacheKey ~= track.key
end

local function markFetchProgress()
  if fetchState == "loading" then
    loadingSince = nowMs()
  end
end

-- An explicit user action (right-click refresh, IPC, changing a lyrics setting)
-- earns a fresh retry budget. Deliberately not folded into scheduleLyricsRefresh:
-- failLoading() schedules a forced refresh too, and resetting there would make
-- the retry loop unbounded.
local function resetRetryBudget()
  retryKey = track.key
  retryCount = 0
end

local function tryPlayerEmbeddedLyrics(cacheKey, token, callback)
  local busName = track.busName
  if busName == nil or busName == "" then
    callback(nil)
    return
  end
  local cmd = busctlMetadataCommand(busName)
  local accepted = noctalia.runAsync(cmd, function(result)
    if isStale(token, cacheKey) then
      callback(nil)
      return
    end
    markFetchProgress()
    if not result or result.exitCode ~= 0 then
      callback(nil)
      return
    end
    local meta = parseMetadataJson(result.stdout or "")
    if not meta then
      callback(nil)
      return
    end
    local _text, kind, payload = extractLyricsFromMetadataDict(meta)
    if kind == "ready" then
      callback({ state = "ready", entries = payload, plainLines = {}, error = "", source = "player" })
      return
    end
    if kind == "plain" then
      callback({ state = "plain", entries = {}, plainLines = payload, error = "", source = "player" })
      return
    end
    callback(nil)
  end, 3000)
  if not accepted then
    callback(nil)
  end
end

-- Hand raw provider text to the sliced parser instead of parsing inline. `finish`
-- is the source's continuation: it takes a result table (or nil to fall through
-- to the next source) exactly like the old inline callbacks did. Only `token`,
-- `cacheKey`, `finish` and at least one body are required.
-- QQ Music word-timed lyrics need `openssl zlib -d` after the in-Luau DES pass.
-- Probed once; when unsupported QQ simply delivers plain LRC (no fill sweep).
local qrcInflateSupported = false

local function probeQrcInflate()
  local accepted = noctalia.runAsync({ "sh", "-c", "printf qrc | openssl zlib | openssl zlib -d" }, function(result)
    qrcInflateSupported = result ~= nil and result.exitCode == 0 and result.stdout == "qrc"
    if not qrcInflateSupported then
      log("openssl has no zlib support; QQ Music word timing disabled")
    end
  end, 3000)
  if not accepted then
    log("openssl zlib probe not started; QQ Music word timing disabled")
  end
end

local QRC_DECRYPT_SLICE_SEC = 0.006

local function startPrimaryScan(job)
  if string.find(job.words, "%S") then
    job.scan, job.step = newYrcScan(job.words, job.wordsQrc), stepYrcScan
  else
    job.scan, job.step = newLrcScan(job.lrc), stepLrcScan
  end
end

-- Inflate the decrypted QRC through openssl. Any failure ends in plain LRC.
local function inflateQrc(job, bytes)
  job.waiting = true
  local path = `{noctalia.pluginDataDir()}/qrc-{job.token}.z`
  local function finish(xml)
    noctalia.removeFile(path)
    if parseJob ~= job then
      return
    end
    job.waiting = false
    markFetchProgress()
    local ok, content = pcall(qrc.lyricContent, xml)
    job.words = if ok then content else ""
    job.wordsQrc = true
    startPrimaryScan(job)
  end
  if not noctalia.writeFile(path, bytes) then
    finish("")
    return
  end
  local accepted = noctalia.runAsync({ "openssl", "zlib", "-d", "-in", path }, function(result)
    finish(if result and result.exitCode == 0 then result.stdout or "" else "")
  end, 3000)
  if not accepted then
    finish("")
  end
end

local function enqueueParseJob(job)
  job.lrc = job.lrc or ""
  job.tlyric = job.tlyric or ""
  job.romalrc = job.romalrc or ""
  job.plain = job.plain or ""
  job.words = job.words or ""
  job.secondary = 1
  -- Word-timed body (when the source has one) is the primary track; plain LRC
  -- is the fallback if it turns out empty. Encrypted QRC is decrypted first.
  job.decrypt = if job.qrcHex and qrcInflateSupported then qrc.newDecrypt(job.qrcHex) else nil
  if job.decrypt == nil then
    startPrimaryScan(job)
  end
  parseJob = job
end

-- Advance the job by one slice. True once every body has been consumed.
-- job.entries stays nil until the primary LRC is done, which is what tells the
-- secondary passes apart from the primary one.
local function advanceParseJob(job)
  if job.decrypt ~= nil then
    if qrc.stepDecrypt(job.decrypt, QRC_DECRYPT_SLICE_SEC) then
      local bytes = job.decrypt.bytes
      job.decrypt = nil
      inflateQrc(job, bytes)
    end
    return false
  end
  if not job.step(job.scan, if job.step == stepYrcScan then nil else PARSE_SLICE_TAGS) then
    return false
  end
  local parsed = finalizeLrcScan(job.scan)

  if job.entries == nil and #parsed == 0 and job.step == stepYrcScan then
    job.scan, job.step = newLrcScan(job.lrc), stepLrcScan
    return false
  end
  if job.entries == nil then
    job.entries = parsed
    if #parsed == 0 then
      -- No timed cues: fall back to a plain body if the provider gave us one.
      job.plainLines = parsePlainLyrics(job.plain)
      return true
    end
  else
    mergeTimedField(job.entries, parsed, SECONDARY_TRACKS[job.secondary].field, 500)
    job.secondary += 1
  end

  local nextTrack = SECONDARY_TRACKS[job.secondary]
  if nextTrack == nil then
    return true
  end
  job.scan, job.step = newLrcScan(job[nextTrack.source]), stepLrcScan
  return false
end

-- One slice per update() tick. Never retries within a tick: if the budget is
-- already spent, the very next safepoint would trip it again.
local function stepParseJob()
  local job = parseJob
  if job == nil then
    return false
  end
  if isStale(job.token, job.cacheKey) then
    parseJob = nil
    return false
  end
  if job.waiting then
    return false -- openssl is inflating; let the tick do its normal work
  end
  markFetchProgress()

  local ok, done = pcall(advanceParseJob, job)
  if not ok then
    parseJob = nil
    log(`lyrics parse failed: {done}`)
    failLoading("parse")
    return true
  end
  if not done then
    return true
  end

  parseJob = nil
  local entries = job.entries or {}
  local plainLines = job.plainLines or {}
  if #entries > 0 then
    job.finish({ state = "ready", entries = entries, plainLines = {}, error = "" })
  elseif #plainLines > 0 then
    job.finish({ state = "plain", entries = {}, plainLines = plainLines, error = "" })
  else
    job.finish(nil)
  end
  return true
end

-- Per-line secondary fields for the widget (presentation chooses which to show).
local function currentLineField(field)
  if fetchState ~= "ready" or currentLineIndex < 1 or currentLineIndex > #lyricsEntries then
    return ""
  end
  local entry = lyricsEntries[currentLineIndex]
  if type(entry) ~= "table" then
    return ""
  end
  local text = entry[field]
  if text == nil or text == "" then
    return ""
  end
  return tostring(text):gsub("^%s+", ""):gsub("%s+$", "")
end


-- ── Playhead ─────────────────────────────────────────────────────────────────

local function resetPlayhead()
  playhead.ready = false
  playhead.baseMs = 0
  playhead.capturedAt = 0
  playhead.isPlaying = false
  playhead.trackKey = ""
  playhead.candidate = nil
end

-- Bumped when the playhead moves by more than jitter (drift fix, seek, track
-- start, play/pause) so the snapshot republishes the widget's fill anchor.
local anchorRevision = 0

local function setPlayheadBaseline(trackKey, positionMs, isPlaying, capturedAt)
  local at = capturedAt or nowMs()
  local pos = math.max(0, math.floor(tonumber(positionMs) or 0))
  local before = playhead.baseMs + (if playhead.isPlaying then at - playhead.capturedAt else 0)
  if not playhead.ready or math.abs(pos - before) > 300 or playhead.isPlaying ~= not not isPlaying then
    anchorRevision += 1
  end
  playhead.trackKey = trackKey or ""
  playhead.baseMs = pos
  playhead.capturedAt = at
  playhead.isPlaying = not not isPlaying
  playhead.ready = playhead.trackKey ~= ""
  playhead.candidate = nil
end

local function estimatePositionMs()
  if not playhead.ready then
    return 0
  end
  if not playhead.isPlaying then
    return playhead.baseMs
  end
  local elapsed = nowMs() - playhead.capturedAt
  if elapsed < 0 or elapsed ~= elapsed then
    return playhead.baseMs
  end
  local pos = playhead.baseMs + elapsed
  if track.duration > 0 then
    pos = math.min(pos, track.duration * 1000)
  end
  return math.floor(pos)
end

-- Player Position samples drive the playhead; between samples it free-runs on
-- the local monotonic clock. Small differences are latency jitter, moderate ones
-- are drift and get corrected at once. A big jump (seek, track start, or a
-- player reporting a stale position) is only trusted once the next sample agrees
-- with it, so one bad sample can never move the lyrics.
local PLAYHEAD_JITTER_MS = 300 -- players update Position in ~200ms steps
local PLAYHEAD_JUMP_MS = 1500
local PLAYHEAD_CONFIRM_MS = 500

local function positionAt(pos, at, isPlaying, t)
  if isPlaying then
    return pos + math.max(0, t - at)
  end
  return pos
end

local function syncPlayhead(observedMs, isPlaying, sampledAt)
  local key = track.key
  if key == "" then
    resetPlayhead()
    return
  end
  if not playhead.ready or playhead.trackKey ~= key or playhead.trustNext then
    playhead.trustNext = false
    setPlayheadBaseline(key, observedMs, isPlaying, sampledAt)
    return
  end

  local estimated = positionAt(playhead.baseMs, playhead.capturedAt, playhead.isPlaying, sampledAt)
  local deviation = math.abs(observedMs - estimated)
  if deviation <= PLAYHEAD_JITTER_MS and isPlaying == playhead.isPlaying then
    playhead.candidate = nil
    -- Players publish Position in coarse steps, so a sample can lag the truth
    -- but never lead it: catch up when it is ahead, ignore it when behind.
    if observedMs > estimated then
      setPlayheadBaseline(key, observedMs, isPlaying, sampledAt)
    end
    return
  end
  if deviation <= PLAYHEAD_JUMP_MS then
    setPlayheadBaseline(key, observedMs, isPlaying, sampledAt)
    return
  end

  local c = playhead.candidate
  if c ~= nil and math.abs(observedMs - positionAt(c.pos, c.at, c.isPlaying, sampledAt)) <= PLAYHEAD_CONFIRM_MS then
    setPlayheadBaseline(key, observedMs, isPlaying, sampledAt)
    return
  end
  playhead.candidate = { pos = observedMs, at = sampledAt, isPlaying = isPlaying }
  -- Keep the free-running clock, but follow a play/pause change right away.
  if isPlaying ~= playhead.isPlaying then
    local keep = playhead.candidate
    setPlayheadBaseline(key, estimated, isPlaying, sampledAt)
    playhead.candidate = keep
  end
end

-- ── Snapshot publish ─────────────────────────────────────────────────────────

local function sourceDisplayName(sourceKey)
  if sourceKey == "netease" then
    return noctalia.tr("status.source_netease")
  end
  if sourceKey == "qqmusic" then
    return noctalia.tr("status.source_qqmusic")
  end
  if sourceKey == "lrclib" then
    return noctalia.tr("status.source_lrclib")
  end
  if sourceKey == "player" then
    return noctalia.tr("status.source_player")
  end
  return cleanText(sourceKey)
end

local function stateLabel()
  if fetchState == "loading" then
    return noctalia.tr("status.loading")
  end
  if fetchState == "ready" then
    return noctalia.tr("status.ready")
  end
  if fetchState == "plain" then
    return noctalia.tr("status.plain")
  end
  if fetchState == "empty" then
    return noctalia.tr("status.empty")
  end
  if fetchState == "error" then
    return noctalia.tr("status.error")
  end
  if fetchState == "no-track" then
    return noctalia.tr("status.no_track")
  end
  return noctalia.tr("status.idle")
end

local function statusRoleFor(state)
  if state == "ready" then
    return "primary"
  end
  if state == "plain" then
    return "secondary"
  end
  if state == "loading" then
    return "tertiary"
  end
  if state == "error" then
    return "error"
  end
  return "outline"
end

local function currentLineText()
  if currentLineIndex >= 1 and currentLineIndex <= #lyricsEntries then
    return lyricsEntries[currentLineIndex].text or ""
  end
  return ""
end

local function plainExcerpt()
  if #plainLyricsLines > 0 then
    return plainLyricsLines[1]
  end
  return ""
end

local function barText()
  local line = currentLineText()
  if fetchState == "ready" and line ~= "" then
    return line
  end
  local plain = plainExcerpt()
  if fetchState == "plain" and plain ~= "" then
    return plain
  end
  if fetchState == "loading" then
    return stateLabel()
  end
  local summary = formatTrack(track.title, track.artist)
  if summary ~= "" then
    return summary
  end
  return stateLabel()
end

-- Tooltip as { key, value } rows; the host lays them out as an aligned table.
local function tooltipRows()
  local rows = {}
  local function add(labelKey, value)
    if value ~= nil and value ~= "" then
      table.insert(rows, { noctalia.tr(labelKey), value })
    end
  end
  add("tooltip.title", track.title)
  add("tooltip.artist", track.artist)
  add("tooltip.player", track.identity)
  add("tooltip.state", stateLabel())
  if currentLyricsSource ~= "" then
    add("tooltip.source", sourceDisplayName(currentLyricsSource))
  end
  return rows
end

-- Change detection for the rows above.
local function tooltipKey(rows)
  local parts = {}
  for _, row in ipairs(rows) do
    table.insert(parts, `{row[1]}={row[2]}`)
  end
  return table.concat(parts, "\n")
end

-- Word timing of the current line for the widget's fill sweep, or nil when the
-- source had no word-timed lyrics (no sweep then: guessing reads as wrong).
local function currentLineWords()
  if fetchState ~= "ready" or currentLineIndex < 1 or currentLineIndex > #lyricsEntries then
    return nil
  end
  return lyricsEntries[currentLineIndex].words
end

local function lyricAdvanceMs()
  return tonumber(cfg("lyricAdvanceMs")) or 0
end

local function publishSnapshot()
  local snap = {
    hasPlayer = track.hasPlayer,
    hasActiveTrack = track.hasActiveTrack,
    trackTitle = track.title,
    trackArtist = track.artist,
    trackAlbum = track.album,
    trackDurationMs = track.duration * 1000,
    trackKey = track.key,
    playerIdentity = track.identity,
    playerDesktopEntry = track.desktopEntry,
    busName = track.busName,
    isPlaying = track.isPlaying,
    fetchState = fetchState,
    currentLineText = currentLineText(),
    -- Widget picks translation vs romanization (instance setting).
    currentTranslation = currentLineField("translation"),
    currentRomanization = currentLineField("romanization"),
    plainExcerpt = plainExcerpt(),
    currentLyricsSource = currentLyricsSource,
    barText = barText(),
    tooltipRows = tooltipRows(),
    statusRole = statusRoleFor(fetchState),
    lyricRevision = lyricRevision,
    -- Fill sweep: the widget extrapolates position from this anchor on its own
    -- clock (noctalia.nowMs is shared wall time), so only rebases republish.
    lineWords = currentLineWords(),
    anchorPosMs = playhead.baseMs + lyricAdvanceMs(),
    anchorAt = playhead.capturedAt,
    anchorPlaying = playhead.ready and playhead.isPlaying,
  }
  local key = table.concat({
    snap.fetchState,
    snap.barText,
    snap.currentTranslation or "",
    snap.currentRomanization or "",
    tooltipKey(snap.tooltipRows),
    snap.statusRole,
    tostring(snap.hasActiveTrack),
    tostring(snap.isPlaying),
    tostring(snap.lyricRevision),
    tostring(anchorRevision),
  }, "|")
  if key == lastPublishedKey then
    return
  end
  lastPublishedKey = key
  noctalia.state.set("snapshot", snap)
end

local function updateCurrentLine(force)
  if fetchState ~= "ready" or #lyricsEntries == 0 then
    if currentLineIndex ~= -1 or force then
      currentLineIndex = -1
      lyricRevision += 1
    end
    return
  end
  local pos = math.max(0, estimatePositionMs() + lyricAdvanceMs())
  local nextIndex = findLineIndex(lyricsEntries, pos)
  if nextIndex ~= currentLineIndex or force then
    currentLineIndex = nextIndex
    lyricRevision += 1
  end
end

-- ── Cache ────────────────────────────────────────────────────────────────────

local function storeCache(cacheKey, result)
  lyricsCache[cacheKey] = result
  local order = {}
  for _, k in ipairs(lyricsCacheOrder) do
    if k ~= cacheKey then
      table.insert(order, k)
    end
  end
  table.insert(order, cacheKey)
  while #order > CACHE_LIMIT do
    local evicted = table.remove(order, 1)
    lyricsCache[evicted] = nil
  end
  lyricsCacheOrder = order
end

local function applyResult(result, cacheKey)
  result = result or { state = "empty", entries = {}, plainLines = {}, error = "", source = "" }
  storeCache(cacheKey, result)
  -- Fetch reached a terminal state: drop any pending parse, disarm the stall
  -- watchdog, and forget retries for this track.
  parseJob = nil
  loadingSince = 0
  if cacheKey == retryKey then
    retryCount = 0
  end
  fetchState = result.state or "empty"
  lyricsEntries = result.entries or {}
  plainLyricsLines = result.plainLines or {}
  if fetchState == "ready" or fetchState == "plain" then
    currentLyricsSource = result.source or ""
  else
    currentLyricsSource = ""
  end
  if cacheKey ~= "" and currentLyricsSource ~= "" then
    local sk = `{cacheKey}::{currentLyricsSource}`
    if sk ~= loggedSourceKey then
      log(`[Title] {track.title} [Source] {sourceDisplayName(currentLyricsSource)}`)
      loggedSourceKey = sk
    end
  end
  updateCurrentLine(true)
  publishSnapshot()
end

local function resetLyricsState(newState)
  fetchState = newState
  lyricsEntries = {}
  plainLyricsLines = {}
  currentLineIndex = -1
  currentLyricsSource = ""
  loggedSourceKey = ""
  -- Arm / disarm the stall watchdog alongside the state it guards.
  loadingSince = if newState == "loading" then nowMs() else 0
  -- Keep playhead when still on the same track (e.g. force refresh); clear only
  -- when leaving an active track.
  if newState == "idle" or newState == "no-track" then
    resetPlayhead()
  end
  lyricRevision += 1
  publishSnapshot()
end

-- Enter the "searching" state for a fetch that is about to start.
local function enterLoading()
  parseJob = nil
  resetLyricsState("loading")
end

-- ── Lyrics fetch orchestration ───────────────────────────────────────────────

local function normalizeSource(sourceKey)
  if sourceKey == "netease" or sourceKey == "qqmusic" or sourceKey == "lrclib" then
    return sourceKey
  end
  return "netease"
end

local function lyricsSourceOrder()
  local preferred = normalizeSource(cfg("primaryLyricsSource"))
  local order = { preferred }
  for _, key in ipairs(FALLBACK_ORDER) do
    if key ~= preferred then
      table.insert(order, key)
    end
  end
  return order
end

local sourceCtx = {
  qrcAvailable = function()
    return qrcInflateSupported
  end,
  track = track,
  isStale = isStale,
  markFetchProgress = markFetchProgress,
  enqueueParseJob = enqueueParseJob,
  log = log,
}
local fetchLrcLib = require("./sources/lrclib.luau")(sourceCtx)
local fetchNetease = require("./sources/netease.luau")(sourceCtx)
local fetchQQMusic = require("./sources/qqmusic.luau")(sourceCtx)

-- forward decl
local fetchNextSource
local loadLyrics

local function fetchFromSource(sourceKey, cacheKey, token, callback)
  if sourceKey == "netease" then
    fetchNetease(cacheKey, token, callback)
  elseif sourceKey == "qqmusic" then
    fetchQQMusic(cacheKey, token, callback)
  else
    fetchLrcLib(cacheKey, token, callback)
  end
end

fetchNextSource = function(cacheKey, token, sources, index)
  if isStale(token, cacheKey) then
    return
  end
  if index > #sources then
    applyResult({ state = "empty", entries = {}, plainLines = {}, error = "", source = "" }, cacheKey)
    return
  end
  -- Starting a new source counts as progress for the stall watchdog.
  markFetchProgress()
  local sourceKey = sources[index]
  fetchFromSource(sourceKey, cacheKey, token, function(result)
    if isStale(token, cacheKey) then
      return
    end
    if result then
      result.source = sourceKey
      applyResult(result, cacheKey)
      return
    end
    fetchNextSource(cacheKey, token, sources, index + 1)
  end)
end

loadLyrics = function(forceRefresh)
  if not track.hasActiveTrack then
    resetLyricsState(if track.hasPlayer then "no-track" else "idle")
    return
  end
  local cacheKey = track.key
  if cacheKey == "" then
    resetLyricsState("no-track")
    return
  end

  fetchToken += 1
  parseJob = nil
  local token = fetchToken
  local preferPlayer = cfg("preferPlayerLyrics")
  if preferPlayer == nil then
    preferPlayer = false
  end

  local function useCacheOrNetwork()
    if isStale(token, cacheKey) then
      return
    end
    local cached = lyricsCache[cacheKey]
    if not forceRefresh and type(cached) == "table" then
      -- Don't reuse player-sourced cache when preferPlayerLyrics is off.
      if preferPlayer or cached.source ~= "player" then
        applyResult(cached, cacheKey)
        return
      end
    end

    enterLoading()
    fetchNextSource(cacheKey, token, lyricsSourceOrder(), 1)
  end

  if preferPlayer and track.busName ~= "" then
    enterLoading()
    tryPlayerEmbeddedLyrics(cacheKey, token, function(result)
      if isStale(token, cacheKey) then
        return
      end
      if result then
        applyResult(result, cacheKey)
        return
      end
      useCacheOrNetwork()
    end)
    return
  end

  useCacheOrNetwork()
end

local function scheduleLyricsRefresh(force)
  pendingForceRefresh = pendingForceRefresh or not not force
  lastFetchScheduleAt = nowMs()
end

local function consumeScheduledFetch()
  if lastFetchScheduleAt <= 0 then
    return
  end
  if (nowMs() - lastFetchScheduleAt) < 250 then
    return
  end
  local force = pendingForceRefresh
  pendingForceRefresh = false
  lastFetchScheduleAt = 0
  loadLyrics(force)
end

-- A fetch that never lands would otherwise leave the widget on "searching"
-- forever: the continuation chain is the only thing that advances fetchState, so
-- one dropped callback (transport failure, a throw mid-chain) wedges it.
-- Retry once, then settle on "empty" so the bar shows something truthful.
--
-- Note this cannot rescue a *runtime* auto-disable. Three CPU-budget overruns in
-- a row make Noctalia stop delivering events to this plugin, update() included,
-- and nothing here runs again until the plugin reloads. Avoiding overruns in the
-- first place is the sliced parser's job; this is only for stalled fetches.
failLoading = function(reason)
  fetchToken += 1
  parseJob = nil
  loadingSince = 0
  if track.key ~= retryKey then
    retryKey = track.key
    retryCount = 0
  end
  if retryCount < MAX_FETCH_RETRIES then
    retryCount += 1
    log(`fetch stalled ({reason}); retry {retryCount}/{MAX_FETCH_RETRIES}`)
    scheduleLyricsRefresh(true)
    return
  end
  log(`fetch stalled ({reason}); giving up until track change or manual refresh`)
  resetLyricsState("empty")
end

local function checkFetchStall(t)
  if fetchState ~= "loading" or loadingSince <= 0 then
    return
  end
  -- Sources run serially and NetEase chains four async legs, so measure time
  -- since the last sign of life rather than total elapsed.
  if (t - loadingSince) < LOADING_STALL_MS then
    return
  end
  failLoading("timeout")
end

-- ── MPRIS polling ────────────────────────────────────────────────────────────

local function applyActivePlayer(info)
  local allowed = info ~= nil and info.found and playerAllowed(info.identity, info.desktopEntry)
  if not allowed then
    -- No player, or only a filtered one: drop the track but remember which
    -- player is active so the tooltip/state stays truthful.
    local had = track.hasPlayer or track.hasActiveTrack
    local found = info ~= nil and info.found
    track.hasPlayer = false
    track.hasActiveTrack = false
    track.title = ""
    track.artist = ""
    track.album = ""
    track.duration = 0
    track.key = ""
    track.busName = if found then info.busName else ""
    track.identity = if found then info.identity else ""
    track.desktopEntry = if found then info.desktopEntry else ""
    track.isPlaying = false
    if had then
      resetLyricsState("idle")
    else
      publishSnapshot()
    end
    return
  end

  local durationSec = 0
  if info.lengthMs > 0 then
    durationSec = math.floor((info.lengthMs / 1000) + 0.5)
  end
  local nextKey = buildTrackKey(info.title, info.artist, info.album)
  local previousKey = track.key
  local trackChanged = nextKey ~= previousKey
  local playingChanged = info.isPlaying ~= track.isPlaying

  track.hasPlayer = true
  track.hasActiveTrack = info.title ~= "" or info.artist ~= ""
  track.title = info.title
  track.artist = info.artist
  track.album = info.album
  -- Keep last known duration if this sample omits length (common right after skip).
  if durationSec > 0 or trackChanged then
    track.duration = durationSec
  end
  track.key = nextKey
  track.busName = info.busName
  track.identity = info.identity
  track.desktopEntry = info.desktopEntry
  track.isPlaying = info.isPlaying

  if trackChanged then
    -- Skipping to a new track starts at 0; joining one already playing (shell
    -- start, player appears) starts from the host's guess. Either way the
    -- player's own Position, polled right away, confirms or corrects it.
    local guess = if previousKey == "" then info.positionMs else 0
    setPlayheadBaseline(nextKey, guess, info.isPlaying, nowMs())
    lastPosPollAt = 0
  elseif playingChanged and playhead.ready then
    setPlayheadBaseline(nextKey, estimatePositionMs(), info.isPlaying, nowMs())
    lastPosPollAt = 0
  end
  if trackChanged then
    -- Prefer cache immediately so we don't flash "searching" on a known track.
    -- Network path still goes through the debounced schedule.
    local preferPlayer = cfg("preferPlayerLyrics")
    if preferPlayer == nil then
      preferPlayer = false
    end
    local cached = lyricsCache[nextKey]
    if type(cached) == "table" and (preferPlayer or cached.source ~= "player") then
      fetchToken += 1
      applyResult(cached, nextKey)
    else
      enterLoading()
      scheduleLyricsRefresh(false)
    end
  elseif not track.hasActiveTrack then
    if fetchState ~= "no-track" then
      resetLyricsState("no-track")
    end
  elseif playingChanged then
    updateCurrentLine(false)
  end
  publishSnapshot()
end

-- Remembered player. The host's active player can move to a filtered one
-- (pausing SPlayer hands it to a browser tab) or to none. Instead of going idle,
-- keep following our last allowed player directly over busctl until it goes away
-- or the host picks another allowed player.
local pinned = false

-- With nothing to remember yet (plugin start, or the host had a browser tab
-- active all along), look through every player for an allowed one that is
-- playing. A paused one is not adopted: it may have sat idle for days, and
-- remembering a player only makes sense once the user has been listening to it.
-- Its position here is only the cold-start guess; the player's own Position
-- takes over on the next poll.
local PLAYER_SCAN_MS = 2000
local lastPlayerScanAt = 0
local playerScanInFlight = false

local function pickAllowedPlayer(stdout)
  local decoded = noctalia.json.decode(stdout)
  local list = type(decoded) == "table" and type(decoded.data) == "table" and decoded.data[1]
  if type(list) ~= "table" then
    return nil
  end
  for _, raw in ipairs(list) do
    local p = {}
    for k, node in pairs(raw) do
      p[k] = variantData(node)
    end
    local identity, desktopEntry = cleanText(p.identity), cleanText(p.desktop_entry)
    local title = cleanText(p.title)
    if title ~= "" and cleanText(p.playback_status) == "Playing" and playerAllowed(identity, desktopEntry) then
      local artists = {}
      for _, a in ipairs(if type(p.artists) == "table" then p.artists else {}) do
        local name = cleanText(a)
        if name ~= "" then
          table.insert(artists, name)
        end
      end
      local info = {
        found = true,
        busName = cleanText(p.bus_name),
        identity = identity,
        desktopEntry = desktopEntry,
        title = title,
        artist = table.concat(artists, ", "),
        album = cleanText(p.album),
        positionMs = math.max(0, math.floor((tonumber(p.position_us) or 0) / 1000)),
        lengthMs = math.max(0, math.floor((tonumber(p.length_us) or 0) / 1000)),
        isPlaying = true,
      }
      return info
    end
  end
  return nil
end

local function scanForAllowedPlayer(hostInfo)
  local t = nowMs()
  if playerScanInFlight or t - lastPlayerScanAt < PLAYER_SCAN_MS then
    return
  end
  lastPlayerScanAt = t
  playerScanInFlight = true
  local accepted = noctalia.runAsync({
    "busctl", "--user", "call", "dev.noctalia.Mpris", "/dev/noctalia/Mpris",
    "dev.noctalia.Mpris", "GetPlayers", "--json=short",
  }, function(result)
    playerScanInFlight = false
    if track.hasActiveTrack then
      return -- something took over meanwhile
    end
    local info = if result and result.exitCode == 0 then pickAllowedPlayer(result.stdout or "") else nil
    if info ~= nil then
      pinned = true
      applyActivePlayer(info)
    else
      applyActivePlayer(hostInfo)
    end
  end, 2000)
  if not accepted then
    playerScanInFlight = false
  end
end

local function pollActivePlayer()
  local info = readActivePlayer()
  local allowed = info.found and playerAllowed(info.identity, info.desktopEntry)
  if allowed then
    pinned = false
    applyActivePlayer(info)
    return
  end
  -- Keep following the remembered player, unless it is paused and the host's
  -- (filtered) player is playing: the user has moved on to that one.
  local otherPlaying = info.found and info.isPlaying
  if track.hasActiveTrack and track.busName ~= "" and info.busName ~= track.busName
    and (track.isPlaying or not otherPlaying) then
    pinned = true
    return
  end
  pinned = false
  if not track.hasActiveTrack then
    scanForAllowedPlayer(info)
    return
  end
  applyActivePlayer(info)
end

-- Position comes from the player itself, not the host. Noctalia's MprisService
-- normalizes positions with a per-track offset ("previous track continuation"
-- heuristic) that can stick for a whole song and leave the host clock minutes
-- behind the player (seen with SPlayer-Next: player 228s, host 123s).
-- One busctl call reads Position and PlaybackStatus together.
local posPollInFlight = false
local busctlMissingNotified = false

-- `busctl get-property ... --json=short` prints one JSON value per line, in the
-- order the properties were requested.
local function parsePropertyLines(stdout)
  local values = {}
  for line in string.gmatch(stdout, "[^\n]+") do
    local decoded = noctalia.json.decode(line)
    table.insert(values, if type(decoded) == "table" then decoded.data else nil)
  end
  return values
end

-- While pinned, the host no longer reports this player, so read its track too.
local function pinnedTrackInfo(busName, isPlaying, positionMs, metaData)
  if type(metaData) ~= "table" then
    return nil
  end
  local meta = {}
  for key, node in pairs(metaData) do
    meta[key] = variantData(node)
  end
  local artists = {}
  if type(meta["xesam:artist"]) == "table" then
    for _, a in ipairs(meta["xesam:artist"]) do
      local name = cleanText(a)
      if name ~= "" then
        table.insert(artists, name)
      end
    end
  end
  return {
    found = true,
    busName = busName,
    identity = track.identity,
    desktopEntry = track.desktopEntry,
    title = cleanText(meta["xesam:title"]),
    artist = table.concat(artists, ", "),
    album = cleanText(meta["xesam:album"]),
    positionMs = positionMs,
    lengthMs = math.max(0, math.floor((tonumber(meta["mpris:length"]) or 0) / 1000)),
    isPlaying = isPlaying,
  }
end

local function pollPosition()
  if posPollInFlight or not track.hasActiveTrack or track.busName == "" then
    return
  end
  if not noctalia.commandExists("busctl") then
    if not busctlMissingNotified then
      busctlMissingNotified = true
      noctalia.notifyError(noctalia.tr("errors.plugin_title"), noctalia.tr("errors.busctl_missing"))
    end
    return
  end
  posPollInFlight = true
  local key, busName, wasPinned = track.key, track.busName, pinned
  local argv = {
    "busctl", "--user", "get-property", busName, "/org/mpris/MediaPlayer2",
    "org.mpris.MediaPlayer2.Player", "Position", "PlaybackStatus",
  }
  if wasPinned then
    table.insert(argv, "Metadata")
  end
  table.insert(argv, "--json=short")
  local sentAt = nowMs()
  local accepted = noctalia.runAsync(argv, function(result)
    posPollInFlight = false
    if key ~= track.key or busName ~= track.busName then
      return
    end
    if not result or result.exitCode ~= 0 then
      -- The remembered player is gone (closed / crashed): let the host decide.
      if wasPinned and pinned then
        pinned = false
        applyActivePlayer(readActivePlayer())
      end
      return
    end
    local values = parsePropertyLines(result.stdout or "")
    local us = tonumber(values[1])
    if us == nil or us < 0 then
      return
    end
    local positionMs = math.floor(us / 1000)
    local isPlaying = if type(values[2]) == "string" then values[2] == "Playing" else track.isPlaying
    if wasPinned and pinned then
      local info = pinnedTrackInfo(busName, isPlaying, positionMs, values[3])
      if info ~= nil and buildTrackKey(info.title, info.artist, info.album) ~= key then
        applyActivePlayer(info) -- track changed while paused in the background
        return
      end
    end
    -- The player answered somewhere inside the round trip; split the difference.
    local sampledAt = sentAt + math.floor((nowMs() - sentAt) / 2)
    track.isPlaying = isPlaying
    syncPlayhead(positionMs, isPlaying, sampledAt)
    updateCurrentLine(false)
    publishSnapshot()
  end, 2000)
  if not accepted then
    posPollInFlight = false
  end
end

-- ── Commands / IPC / config ──────────────────────────────────────────────────

local function forceRefresh()
  resetRetryBudget()
  scheduleLyricsRefresh(true)
end

local function consumeCommand()
  local cmd = noctalia.state.get("command")
  if type(cmd) ~= "table" then
    return
  end
  noctalia.state.set("command", nil)
  if cmd.op == "refresh" then
    forceRefresh()
  end
end

function onIpc(event, _payload)
  if event == "refresh" then
    forceRefresh()
  end
end

local lastLyricsFetchFp = lyricsConfigFingerprint()

function onConfigChanged()
  -- Service owns filter/source/timing only. Presentation is per-widget instance.
  local fp = lyricsConfigFingerprint()
  local changed = fp ~= lastLyricsFetchFp
  lastLyricsFetchFp = fp

  if not changed then
    updateCurrentLine(true)
    publishSnapshot()
    return
  end

  if track.key ~= "" then
    lyricsCache[track.key] = nil
  end
  if track.hasPlayer and not playerAllowed(track.identity, track.desktopEntry) then
    applyActivePlayer(nil)
    return
  end
  resetRetryBudget()
  scheduleLyricsRefresh(true)
  updateCurrentLine(true)
  publishSnapshot()
end

-- After system sleep the player may have moved on (or been closed) and any
-- in-flight lyrics request is likely dead. Let the next player sample rebase the
-- playhead without confirmation, poll at once, and retry an unfinished fetch.
function onResume()
  playhead.trustNext = true
  lastActivePollAt = 0
  lastPosPollAt = 0
  if fetchState == "loading" or fetchState == "error" then
    resetRetryBudget()
    scheduleLyricsRefresh(true)
  end
end

-- ── Tick ─────────────────────────────────────────────────────────────────────

function update()
  noctalia.setUpdateInterval(TICK_MS)

  -- update() gets 12ms of thread CPU (kUpdateBudget), less than a callback does.
  -- When a parse slice runs, give it the whole tick: polling and publishing can
  -- wait 100ms, and the playhead free-runs on local interpolation meanwhile.
  if stepParseJob() then
    return
  end

  consumeCommand()
  consumeScheduledFetch()

  local t = nowMs()
  checkFetchStall(t)
  if (t - lastActivePollAt) >= ACTIVE_POLL_MS then
    lastActivePollAt = t
    pollActivePlayer()
  end
  -- Resync often while playing; slower while paused so seeks still show up.
  local posInterval = if track.isPlaying then POS_POLL_MS else PAUSED_POS_POLL_MS
  if track.hasActiveTrack and (t - lastPosPollAt) >= posInterval then
    lastPosPollAt = t
    pollPosition()
  end

  if fetchState == "ready" then
    updateCurrentLine(false)
  end
  publishSnapshot()
end

-- bootstrap
probeQrcInflate()
publishSnapshot()
pollActivePlayer()
