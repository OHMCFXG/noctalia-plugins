--!nonstrict
-- LRC parsing: sliced scanner (stays under the host CPU budget), plain-text
-- fallback, line lookup, and merging translation/romanization tracks.

local text = require("./text.luau")
local cleanText = text.cleanText

local function parseFraction(raw)
  if raw == nil or raw == "" then
    return 0
  end
  local digits = tostring(raw):gsub("[^0-9]", "")
  if digits == "" then
    return 0
  end
  if #digits == 1 then
    return tonumber(digits) * 100
  end
  if #digits == 2 then
    return tonumber(digits) * 10
  end
  return tonumber(digits:sub(1, 3))
end

local function parseTimestamp(token)
  local raw = cleanText(token)
  if raw == "" then
    return nil
  end
  local parts = {}
  for part in string.gmatch(raw, "[^:]+") do
    table.insert(parts, part)
  end
  if #parts < 2 or #parts > 3 then
    return nil
  end
  local hours, minutes, secondChunk = 0, 0, ""
  if #parts == 3 then
    hours = tonumber(parts[1])
    minutes = tonumber(parts[2])
    secondChunk = parts[3]
  else
    minutes = tonumber(parts[1])
    secondChunk = parts[2]
  end
  if hours == nil or minutes == nil then
    return nil
  end
  local secParts = {}
  for part in string.gmatch(secondChunk, "[^.,]+") do
    table.insert(secParts, part)
  end
  local seconds = tonumber(secParts[1])
  if seconds == nil then
    return nil
  end
  local millis = parseFraction(secParts[2])
  return (((hours * 60) + minutes) * 60 + seconds) * 1000 + millis
end

-- LRC scanning is the heaviest thing this plugin does, and the host meters it:
-- http callbacks get 25ms of thread CPU (kCallbackBudget), update() only 12ms
-- (kUpdateBudget). Three overruns in a row mark the whole runtime unhealthy and
-- Noctalia stops delivering it events — update() included — so the service
-- freezes until the plugin reloads. The scanner is therefore resumable: the
-- network path advances it one slice per tick instead of parsing in one go.
local MAX_LRC_BYTES = 200000
-- Bounds finalizeLrcScan's table.sort, the one step that runs whole inside a
-- single slice rather than being chunked. Real lyrics stay in the low hundreds of
-- cues (word-timed bodies are one entry per line too), and enhanced-LRC inline
-- timings (`<00:12.00>`) are text to this scanner, not tags. 1200 leaves headroom over
-- anything genuine while keeping the sort far under update()'s 12ms.
local MAX_LRC_ENTRIES = 1200

local function newLrcScan(text)
  local raw = tostring(text or "")
  -- An unclosed '[' makes the tag pattern backtrack over the whole tail at every
  -- '[', so refuse oversized bodies instead of gambling on the budget.
  if #raw > MAX_LRC_BYTES or not string.find(raw, "%S") then
    raw = ""
  end
  return {
    raw = raw,
    lastEnd = 1,
    pendingTimes = {},
    globalOffsetMs = 0,
    result = {},
    scanned = false,
  }
end

-- Emit raw[from..to] once per pending timestamp. File-local rather than a closure
-- inside stepLrcScan, which would allocate one per slice (i.e. per tick).
local function flushScanPending(scan, from, to)
  local pending = scan.pendingTimes
  if #pending == 0 then
    return
  end
  -- cleanText collapses \r, so the body never needs a whole-string gsub pass.
  local lyric = cleanText(scan.raw:sub(from, to))
  if lyric ~= "" then
    local result = scan.result
    for _, t in ipairs(pending) do
      table.insert(result, { timeMs = t, text = lyric })
    end
  end
  scan.pendingTimes = {}
end

-- Walk [tags], consuming at most `maxTags` per call. Text after a timestamp tag
-- belongs to that timestamp until the next timestamp (handles single-line LRC
-- where NetEase/others omit newlines between cues). True once the body is done.
local function stepLrcScan(scan, maxTags)
  if scan.scanned then
    return true
  end
  local raw = scan.raw
  local result = scan.result

  for _ = 1, maxTags do
    local s, e, inner = string.find(raw, "%[([^%]]+)%]", scan.lastEnd)
    if not s then
      flushScanPending(scan, scan.lastEnd, #raw)
      scan.scanned = true
      break
    end

    -- Text between previous tag end and this tag belongs to previous timestamps.
    if s > scan.lastEnd then
      flushScanPending(scan, scan.lastEnd, s - 1)
    end

    local offsetMatch = string.match(inner, "^%s*[Oo][Ff][Ff][Ss][Ee][Tt]%s*:%s*(-?%d+)%s*$")
    if offsetMatch then
      scan.globalOffsetMs = tonumber(offsetMatch) or 0
    else
      local ts = parseTimestamp(inner)
      if ts ~= nil then
        table.insert(scan.pendingTimes, math.max(0, ts + scan.globalOffsetMs))
      end
      -- Non-time tag (ar/ti/al/by…): ignore, do not flush.
    end
    scan.lastEnd = e + 1

    if #result >= MAX_LRC_ENTRIES then
      scan.scanned = true
      break
    end
  end
  return scan.scanned
end

-- Order by time and drop duplicate cues. Providers almost always emit sorted LRC,
-- so check first and skip the comparator sort when it would be a no-op.
local function finalizeLrcScan(scan)
  local result = scan.result
  local sorted = true
  for i = 2, #result do
    local prev, cur = result[i - 1], result[i]
    if cur.timeMs < prev.timeMs or (cur.timeMs == prev.timeMs and cur.text < prev.text) then
      sorted = false
      break
    end
  end
  if not sorted then
    table.sort(result, function(a, b)
      if a.timeMs == b.timeMs then
        return a.text < b.text
      end
      return a.timeMs < b.timeMs
    end)
  end

  local deduped = {}
  for _, item in ipairs(result) do
    local prev = deduped[#deduped]
    if not prev or prev.timeMs ~= item.timeMs or prev.text ~= item.text then
      table.insert(deduped, item)
    end
  end
  return deduped
end

-- ── Word-timed lyrics ───────────────────────────────────────────────────────
-- NetEase yrc: one line per cue, `[lineStart,lineDur](wordStart,wordDur,0)word…`,
-- plus JSON credit lines `{"t":ms,"c":[{"tx":"…"},…]}` that carry no word timing.
-- Each entry gets `durMs` and `words`, a flat array of
-- { firstByte, lastByte, startMs, endMs, … } (1-based, inclusive byte positions
-- into entry.text, matching ui.fillLabel's fillRanges).
local YRC_SLICE_LINES = 24

-- QQ Music QRC (after decryption) is the same idea with the timing tag after
-- the word and no third field: `[lineStart,lineDur]word(wordStart,wordDur)…`.
local function newYrcScan(text, isQrc)
  local raw = tostring(text or "")
  if #raw > MAX_LRC_BYTES or not string.find(raw, "%S") then
    raw = ""
  end
  return { raw = raw, pos = 1, result = {}, scanned = raw == "", qrc = isQrc == true }
end

-- Yields (wordStart, wordDur, word) for each timing tag. Words are the text
-- between tags, so literal parentheses in lyrics ("(Ooh)") survive: only
-- `(digits,digits[,digits])` counts as a tag. yrc puts the tag before its word,
-- QRC after it.
local function wordIterator(body, isQrc)
  local tag = if isQrc then "%((%d+),(%d+)%)" else "%((%d+),(%d+),%-?%d+%)"
  local pos = 1
  local pending = nil -- yrc: tag waiting for the text that follows it
  return function()
    while true do
      local s, e, ws, wd = string.find(body, tag, pos)
      if isQrc then
        if s == nil then
          return nil
        end
        local word = string.sub(body, pos, s - 1)
        pos = e + 1
        return ws, wd, word
      end
      if s == nil then
        if pending == nil then
          return nil
        end
        local word = string.sub(body, pos)
        local p = pending
        pending, pos = nil, #body + 1
        return p[1], p[2], word
      end
      local word = string.sub(body, pos, s - 1)
      local p = pending
      pending, pos = { ws, wd }, e + 1
      if p ~= nil then
        return p[1], p[2], word
      end
    end
  end
end

local function parseYrcLine(line, isQrc)
  local lineStart, lineDur, body = string.match(line, "^%[(%d+),(%d+)%](.*)$")
  if lineStart == nil then
    return nil
  end
  local parts, words, len = {}, {}, 0
  for ws, wd, word in wordIterator(body, isQrc) do
    word = string.gsub(word, "[\r\n]", "")
    if word ~= "" then
      table.insert(parts, word)
      local w0 = tonumber(ws)
      table.insert(words, len + 1)
      table.insert(words, len + #word)
      table.insert(words, w0)
      table.insert(words, w0 + tonumber(wd))
      len += #word
    end
  end
  if len == 0 then
    return nil
  end
  return { timeMs = tonumber(lineStart), durMs = tonumber(lineDur), text = table.concat(parts), words = words }
end

local function parseYrcCredit(line)
  local decoded = noctalia.json.decode(line)
  if type(decoded) ~= "table" or type(decoded.c) ~= "table" then
    return nil
  end
  local parts = {}
  for _, c in ipairs(decoded.c) do
    if type(c) == "table" and type(c.tx) == "string" then
      table.insert(parts, c.tx)
    end
  end
  local text = cleanText(table.concat(parts))
  if text == "" then
    return nil
  end
  return { timeMs = tonumber(decoded.t) or 0, text = text }
end

-- Same contract as stepLrcScan: advance a slice, true once done.
local function stepYrcScan(scan, maxLines)
  local raw = scan.raw
  for _ = 1, maxLines or YRC_SLICE_LINES do
    if scan.scanned then
      break
    end
    local e = string.find(raw, "\n", scan.pos, true)
    local line = string.sub(raw, scan.pos, (e or (#raw + 1)) - 1)
    scan.pos = if e then e + 1 else #raw + 1
    if scan.pos > #raw then
      scan.scanned = true
    end
    local first = string.sub(line, 1, 1)
    local entry = if first == "[" then parseYrcLine(line, scan.qrc)
      elseif first == "{" and not scan.qrc then parseYrcCredit(line)
      else nil
    if entry ~= nil then
      table.insert(scan.result, entry)
    end
    if #scan.result >= MAX_LRC_ENTRIES then
      scan.scanned = true
    end
  end
  return scan.scanned
end

-- One-shot parse, for bodies small enough to stay inside a single call budget
-- (player-embedded metadata). Network responses go through the sliced scanner.
local function parseLrc(text)
  local scan = newLrcScan(text)
  while not stepLrcScan(scan, MAX_LRC_ENTRIES) do
  end
  return finalizeLrcScan(scan)
end

local function parsePlainLyrics(text)
  local raw = tostring(text or "")
  if not string.find(raw, "%S") then
    return {}
  end
  local result = {}
  for line in string.gmatch(raw, "[^\n]+") do
    local cleaned = cleanText(line)
    if cleaned ~= "" and cleaned ~= result[#result] then
      table.insert(result, cleaned)
    end
  end
  return result
end

local function findLineIndex(entries, positionMs)
  if type(entries) ~= "table" or #entries == 0 then
    return -1
  end
  local target = tonumber(positionMs) or 0
  local low, high, best = 1, #entries, -1
  while low <= high do
    local mid = math.floor((low + high) / 2)
    local value = tonumber(entries[mid].timeMs) or 0
    if value <= target then
      best = mid
      low = mid + 1
    else
      high = mid - 1
    end
  end
  -- 1-based index → convert to 0-based for parity with v4, but we use 1-based in Luau
  return best
end

local function mergeTimedField(primary, secondary, field, toleranceMs)
  if type(primary) ~= "table" or type(secondary) ~= "table" or #secondary == 0 then
    return primary
  end
  toleranceMs = tonumber(toleranceMs) or 500
  local j = 1
  local nPrimary = #primary
  if nPrimary == 0 then
    return primary
  end
  for _, s in ipairs(secondary) do
    local text = s.text or ""
    if text ~= "" then
      local st = tonumber(s.timeMs) or 0
      while j < nPrimary do
        local curDist = math.abs((tonumber(primary[j].timeMs) or 0) - st)
        local nextDist = math.abs((tonumber(primary[j + 1].timeMs) or 0) - st)
        if nextDist <= curDist then
          j += 1
        else
          break
        end
      end
      local dist = math.abs((tonumber(primary[j].timeMs) or 0) - st)
      if dist <= toleranceMs then
        local cur = primary[j][field]
        if cur == nil or cur == "" then
          primary[j][field] = text
        end
      end
    end
  end
  return primary
end

return {
  parseFraction = parseFraction,
  parseTimestamp = parseTimestamp,
  MAX_LRC_BYTES = MAX_LRC_BYTES,
  MAX_LRC_ENTRIES = MAX_LRC_ENTRIES,
  newLrcScan = newLrcScan,
  flushScanPending = flushScanPending,
  stepLrcScan = stepLrcScan,
  finalizeLrcScan = finalizeLrcScan,
  parseLrc = parseLrc,
  parsePlainLyrics = parsePlainLyrics,
  findLineIndex = findLineIndex,
  mergeTimedField = mergeTimedField,
  newYrcScan = newYrcScan,
  stepYrcScan = stepYrcScan,
}
