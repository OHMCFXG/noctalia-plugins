--!nonstrict
-- Lyrics embedded in a player's own MPRIS Metadata (xesam:asText and friends).

local text = require("./text.luau")
local cleanText = text.cleanText
local lrc = require("./lrc.luau")
local MAX_LRC_BYTES = lrc.MAX_LRC_BYTES
local parseLrc = lrc.parseLrc
local parsePlainLyrics = lrc.parsePlainLyrics

local function shellQuote(value)
  return "'" .. tostring(value):gsub("'", "'\"'\"'") .. "'"
end

-- Read embedded lyrics from the player's own MPRIS Metadata (not Noctalia's
-- control dict). Keys commonly used by players / KDE / LRC providers.
local PLAYER_LYRIC_META_KEYS = {
  "xesam:asText",
  "xesam:lyrics",
  "xesam:lyric",
  "xesam:lrc",
  "mpris:lyrics",
  "kde:lyrics",
  "lyrics",
  "lyric",
  "syncedLyrics",
  "synced_lyrics",
  "lrc",
  "lrcLyrics",
  "lrc_lyrics",
  "lyricsText",
  "lyricText",
  "lrcText",
}

local function isLikelyLyricsMetaKey(key)
  local k = tostring(key or ""):lower()
  if k == "xesam:astext" then
    return true
  end
  return string.find(k, "lyric", 1, true) ~= nil or string.find(k, "lrc", 1, true) ~= nil
end

local function metaValueToText(value)
  if value == nil then
    return ""
  end
  if type(value) == "table" then
    -- busctl --json wraps as { type=..., data=... }
    if value.data ~= nil then
      return metaValueToText(value.data)
    end
    local parts = {}
    for _, item in ipairs(value) do
      local line = cleanText(item)
      if line ~= "" then
        table.insert(parts, line)
      end
    end
    return table.concat(parts, "\n")
  end
  return tostring(value)
end

-- Reads lyrics the player itself advertises on MPRIS (xesam:asText and friends).
--
-- Unlike the network sources this parses inline, via the one-shot parseLrc, once
-- per candidate — so it is the one path that can still overrun a callback budget.
-- Kept that way deliberately: it is gated behind preferPlayerLyrics (off by
-- default), players advertise one candidate in practice, and MAX_LRC_BYTES caps
-- each body. If that setting ever becomes the default, route this through
-- enqueueParseJob like the network sources instead.
local function extractLyricsFromMetadataDict(dict)
  if type(dict) ~= "table" then
    return ""
  end
  local candidates = {}
  local seen = {}

  local function addCandidate(raw)
    local text = metaValueToText(raw)
    -- Do not cleanText here — preserve newlines for LRC.
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local trimmed = noctalia.string.trim(text)
    if trimmed == "" or seen[trimmed] then
      return
    end
    seen[trimmed] = true
    table.insert(candidates, text)
  end

  for _, key in ipairs(PLAYER_LYRIC_META_KEYS) do
    if dict[key] ~= nil then
      addCandidate(dict[key])
    end
  end
  for key, value in pairs(dict) do
    if isLikelyLyricsMetaKey(key) then
      addCandidate(value)
    end
  end

  for _, text in ipairs(candidates) do
    local synced = parseLrc(text)
    if #synced > 0 then
      return text, "ready", synced
    end
  end
  for _, text in ipairs(candidates) do
    local plain = parsePlainLyrics(text)
    if #plain > 0 then
      return text, "plain", plain
    end
  end
  return "", nil, nil
end

local function variantData(node)
  if type(node) == "table" and node.data ~= nil then
    return node.data
  end
  return node
end

local function parseMetadataJson(raw)
  local decoded, err = noctalia.json.decode(raw)
  if not decoded then
    return nil, err or "json decode failed"
  end
  -- get-property --json=short: { type: "a{sv}", data: { key: {type,data}, ... } }
  local data = decoded.data
  if type(data) ~= "table" then
    return nil, "unexpected metadata shape"
  end
  -- Sometimes nested under data again depending on busctl version
  if data.data ~= nil and type(data.data) == "table" and data.type ~= nil then
    data = data.data
  end
  local meta = {}
  for key, node in pairs(data) do
    meta[key] = variantData(node)
  end
  return meta
end

local function busctlMetadataCommand(busName)
  -- busctl get-property SERVICE OBJECT INTERFACE PROPERTY
  return "busctl --user get-property "
    .. shellQuote(busName)
    .. " /org/mpris/MediaPlayer2 org.mpris.MediaPlayer2.Player Metadata --json=short"
end

return {
  shellQuote = shellQuote,
  PLAYER_LYRIC_META_KEYS = PLAYER_LYRIC_META_KEYS,
  isLikelyLyricsMetaKey = isLikelyLyricsMetaKey,
  metaValueToText = metaValueToText,
  extractLyricsFromMetadataDict = extractLyricsFromMetadataDict,
  variantData = variantData,
  parseMetadataJson = parseMetadataJson,
  busctlMetadataCommand = busctlMetadataCommand,
}
