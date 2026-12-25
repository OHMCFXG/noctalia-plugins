--!nonstrict
-- Text normalization, track keys, and search-candidate scoring.

local function cleanText(value)
  if value == nil then
    return ""
  end
  local text = tostring(value)
  text = text:gsub("[\r\n\t]+", " "):gsub("%s+", " ")
  return noctalia.string.trim(text)
end

local function normalizeText(value)
  local text = cleanText(value):lower()
  text = text:gsub("%b()", " "):gsub("%b[]", " "):gsub("%b{}", " ")
  text = text:gsub("（.-）", " "):gsub("【.-】", " "):gsub("〈.-〉", " "):gsub("《.-》", " ")
  text = text:gsub("%f[%w]feat%.?%f[%W]", " "):gsub("%f[%w]ft%.?%f[%W]", " ")
  text = text:gsub("%f[%w]with%f[%W]", " "):gsub("%f[%w]vs%.?%f[%W]", " ")
  -- Keep letters/digits/CJK; drop common ASCII punctuation only.
  text = text:gsub("[%c!-/:-@%[-`{-~]+", " ")
  return noctalia.string.trim(text:gsub("%s+", " "))
end

local function formatTrack(title, artist)
  title = cleanText(title)
  artist = cleanText(artist)
  if title ~= "" and artist ~= "" then
    return `{artist} - {title}`
  end
  return title ~= "" and title or artist
end

-- Identity is title+artist only. Album/length often arrive a poll later; including
-- them in the key causes a second "track change" (loading flash + re-fetch) mid
-- credit-header. Album is still used for scoring when present.
local function buildTrackKey(title, artist, _album)
  return table.concat({
    normalizeText(title),
    normalizeText(artist),
  }, "::")
end

local function countTokenOverlap(a, b)
  if a == "" or b == "" then
    return 0
  end
  local right = {}
  for token in string.gmatch(b, "%S+") do
    right[token] = true
  end
  local score = 0
  for token in string.gmatch(a, "%S+") do
    if right[token] then
      score += 1
    end
  end
  return score
end

local function scoreTextMatch(target, candidate, exactScore, partialScore)
  if target == "" or candidate == "" then
    return 0
  end
  if target == candidate then
    return exactScore
  end
  if string.find(target, candidate, 1, true) or string.find(candidate, target, 1, true) then
    return partialScore
  end
  return countTokenOverlap(target, candidate) * 5
end

-- HTTP callbacks share a 25ms thread-CPU budget (Noctalia kCallbackBudget).
-- Cap every source the same; early-exit when title+artist+duration match well.
local SEARCH_CANDIDATE_LIMIT = 12
-- title exact(100) + artist exact(70) + duration(35)
local SCORE_EARLY_EXIT = 205

local function makeTrackNorms(track)
  return {
    title = normalizeText(track.title),
    artist = normalizeText(track.artist),
    album = normalizeText(track.album),
    durationMs = math.max(0, math.floor(tonumber(track.duration) or 0)) * 1000,
  }
end

-- Pattern probe rather than trim(): callers pass whole lyric bodies, and trimming
-- one per candidate would allocate a full copy of each just to test emptiness.
local function nonEmptyText(value)
  if value == nil then
    return false
  end
  return string.find(tostring(value), "%S") ~= nil
end

local function scoreTrackCandidate(norms, title, artists, album, durationMs)
  local score = scoreTextMatch(norms.title, normalizeText(title), 100, 55)
  local bestArtist = 0
  if type(artists) == "table" then
    for _, name in ipairs(artists) do
      local s = scoreTextMatch(norms.artist, normalizeText(name), 70, 35)
      if s > bestArtist then
        bestArtist = s
      end
    end
  end
  score += bestArtist
  score += scoreTextMatch(norms.album, normalizeText(album), 20, 10)
  durationMs = tonumber(durationMs) or 0
  if norms.durationMs > 0 and durationMs > 0 and math.abs(norms.durationMs - durationMs) < 5000 then
    score += 35
  end
  return score
end

return {
  cleanText = cleanText,
  normalizeText = normalizeText,
  formatTrack = formatTrack,
  buildTrackKey = buildTrackKey,
  countTokenOverlap = countTokenOverlap,
  scoreTextMatch = scoreTextMatch,
  SEARCH_CANDIDATE_LIMIT = SEARCH_CANDIDATE_LIMIT,
  SCORE_EARLY_EXIT = SCORE_EARLY_EXIT,
  makeTrackNorms = makeTrackNorms,
  nonEmptyText = nonEmptyText,
  scoreTrackCandidate = scoreTrackCandidate,
}
