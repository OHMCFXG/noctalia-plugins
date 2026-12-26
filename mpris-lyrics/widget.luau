--!nonstrict
-- MPRIS Lyrics — bar widget (thin client over service snapshot).
-- Owns presentation only. Track/lyrics data come from the service snapshot.

local snap = noctalia.state.get("snapshot") or {}

-- ── Config helpers ───────────────────────────────────────────────────────────

local function cfgBool(key, fallback)
  local value = noctalia.getConfig(key)
  if value == nil then
    return fallback
  end
  return value == true or value == "true" or value == 1 or value == "1"
end

local function cfgNumber(key, fallback, lo, hi)
  local value = tonumber(noctalia.getConfig(key))
  if value == nil then
    value = fallback
  end
  if lo ~= nil then
    value = math.max(lo, value)
  end
  if hi ~= nil then
    value = math.min(hi, value)
  end
  return value
end

local function cfgString(key, fallback)
  local value = noctalia.getConfig(key)
  if type(value) ~= "string" or value == "" then
    return fallback
  end
  return value
end

-- ── Bar metrics ──────────────────────────────────────────────────────────────

local DEFAULT_BAR_THICKNESS = 34
local CAPSULE_FRACTION = 0.76
local DOT_FRACTION = 0.16
local DEFAULT_ROW_GAP = 6
local TWO_LINE_ROW_GAP = 3

local barThickness = DEFAULT_BAR_THICKNESS

-- Reading through getSetting also subscribes: the host calls onConfigChanged
-- when the path changes, so no polling is needed. Assumes the bar named
-- "default" (per-monitor overrides are not followed).
local function readBarThickness()
  local value = tonumber(noctalia.getSetting("bar.default.thickness"))
  if value ~= nil and value >= 16 and value <= 96 then
    return value
  end
  return DEFAULT_BAR_THICKNESS
end

local function statusDotSize()
  return math.max(6, math.floor(barThickness * CAPSULE_FRACTION * DOT_FRACTION + 0.5))
end

-- ── Snapshot → text ──────────────────────────────────────────────────────────

local function roleColor(role)
  if role == "primary" or role == "secondary" or role == "tertiary" or role == "error" then
    return role
  end
  return "outline"
end

local function mainText()
  local text = snap.barText
  if type(text) == "string" and text ~= "" then
    return text
  end
  return noctalia.tr("status.idle")
end

-- Host textAlign tokens are start|center|end (settings use left|center|right).
local function hostTextAlign(value)
  if value == "left" or value == "start" then
    return "start"
  end
  if value == "right" or value == "end" then
    return "end"
  end
  return "center"
end

local function extraLineText()
  if not cfgBool("showSecondaryLine", false) then
    return ""
  end
  local field
  if cfgString("secondaryLineContent", "translation") == "romanization" then
    field = snap.currentRomanization
  else
    field = snap.currentTranslation
  end
  if type(field) == "string" and field ~= "" then
    return field
  end
  return ""
end

-- ── Layout plan (one place for all presentation knobs) ───────────────────────

local function readLayout()
  local widthMode = cfgString("barWidthMode", "adaptive")
  if widthMode ~= "fixed" then
    widthMode = "adaptive"
  end
  local extra = extraLineText()
  local showExtra = extra ~= ""
  return {
    showDot = cfgBool("showBarStatusDot", true),
    hideWhenIdle = cfgBool("barHideWhenIdle", true),
    maxWidth = math.max(40, cfgNumber("barMaxWidth", 180, 40, 640)),
    widthMode = widthMode,
    fixed = widthMode == "fixed",
    textAlign = hostTextAlign(cfgString("textAlign", "center")),
    padL = cfgNumber("paddingLeft", 3, 0, 32),
    padR = cfgNumber("paddingRight", 3, 0, 32),
    extraText = extra,
    showExtra = showExtra,
    primaryFontSize = cfgNumber("secondaryPrimaryFontSize", 12, 8, 20),
    extraFontSize = cfgNumber("secondaryFontSize", 10, 7, 16),
    lineGap = cfgNumber("secondaryLineGap", -4, -12, 8),
    extraOpacity = cfgNumber("secondaryOpacity", 70, 30, 100) / 100,
    unsungOpacity = cfgNumber("lyricFillUnsungOpacity", 50, 20, 90) / 100,
    rowGap = if showExtra then TWO_LINE_ROW_GAP else DEFAULT_ROW_GAP,
    vertical = barWidget.isVertical(),
  }
end

-- Width budget for the lyric column when mode is fixed (after pads/dot/gaps).
-- Adaptive mode ignores this as a hard cap (no ellipsis); only fixed uses it.
local function lyricColumnWidth(layout, dotSize)
  local padL = if layout.vertical then 0 else layout.padL
  local padR = if layout.vertical then 0 else layout.padR
  local parts = 1 -- lyric column
  if padL > 0 then
    parts += 1
  end
  if layout.showDot then
    parts += 1
  end
  if padR > 0 then
    parts += 1
  end
  local fixed = padL + padR + (if layout.showDot then dotSize else 0)
  local gaps = math.max(0, parts - 1) * layout.rowGap
  return math.max(24, layout.maxWidth - fixed - gaps), padL, padR
end

-- ── UI builders ──────────────────────────────────────────────────────────────

local function makeLabel(text, opts)
  local label = {
    text = text,
    color = opts.color,
    textAlign = opts.textAlign,
  }
  -- Only cap when fixed (or explicit); adaptive omits maxWidth so the label
  -- sizes to full content without ellipsis.
  if opts.maxWidth ~= nil then
    label.maxWidth = opts.maxWidth
  end
  if opts.fontSize ~= nil then
    label.fontSize = opts.fontSize
  end
  if opts.fontWeight ~= nil then
    label.fontWeight = opts.fontWeight
  end
  if opts.baseline ~= nil then
    label.baseline = opts.baseline
  end
  if opts.opacity ~= nil then
    label.opacity = opts.opacity
  end
  -- Current lyric line: primary colour sweeps across it word by word. The
  -- unsung part is dimmed so the sweep stays visible even when the wallpaper
  -- palette makes primary about as light as on_surface.
  if opts.fillRanges ~= nil then
    label.color = "on_surface/" .. tostring(opts.unsungOpacity)
    label.fillColor = "primary"
    label.fillRanges = opts.fillRanges
    label.fillProgress = opts.fillProgress
    return ui.fillLabel(label)
  end
  label.maxLines = 1
  return ui.label(label)
end

-- ── Fill sweep ───────────────────────────────────────────────────────────────
-- The service publishes the current line's word timing plus a playhead anchor;
-- the widget extrapolates on its own clock so the sweep runs between snapshots.
-- Sweep tick per frame-rate preset; the host clamps intervals below 16 ms.
local FILL_TICK_MS = { ["60"] = 16, ["30"] = 33, ["15"] = 66 }
local IDLE_TICK_MS = 1000

-- Returns fillRanges + fillProgress for the current line, or nil when the line
-- has no word timing. words is flat { firstByte, lastByte, startMs, endMs, … };
-- progress is "words fully sung" plus the fraction of the word being sung.
local function fillState()
  local words = snap.lineWords
  if not cfgBool("lyricFill", true) or snap.fetchState ~= "ready" or type(words) ~= "table" or #words < 4 then
    return nil
  end
  local anchorPos, anchorAt = tonumber(snap.anchorPosMs), tonumber(snap.anchorAt)
  if anchorPos == nil or anchorAt == nil then
    return nil
  end
  local pos = anchorPos
  if snap.anchorPlaying then
    pos += math.max(0, noctalia.nowMs() - anchorAt)
  end
  local ranges, progress = {}, 0
  for i = 1, #words - 3, 4 do
    table.insert(ranges, words[i])
    table.insert(ranges, words[i + 1])
    local startMs, endMs = words[i + 2], words[i + 3]
    if pos >= endMs then
      progress += 1
    elseif pos > startMs and endMs > startMs then
      progress += (pos - startMs) / (endMs - startMs)
    end
  end
  -- Quantize so the render key only changes when the sweep visibly moves.
  return ranges, math.floor(progress * 100 + 0.5) / 100
end
-- Force a layout width so host textAlign can shift ink inside the box.
-- (label.width is ignored by the reconciler; stretch columns assign exact width.)
local function forceWidthColumn(child, width)
  return ui.column({
    width = width,
    minWidth = width,
    gap = 0,
    align = "stretch",
    justify = "center",
    flexGrow = 1,
  }, { child })
end

local function buildLyricColumn(main, extra, width, layout, fetchState, fillRanges, progress)
  local mainColor = if fetchState == "ready" or fetchState == "plain" then "on_surface" else "on_surface_variant"
  local align = layout.textAlign
  -- Fixed: cap + force box width for alignment/ellipsis.
  -- Adaptive: no maxWidth → grow with full lyric (no "..." from our side).
  local cap = if layout.fixed then width else nil

  if not layout.showExtra then
    local label = makeLabel(main, {
      maxWidth = cap,
      color = mainColor,
      textAlign = align,
      fillRanges = fillRanges,
      fillProgress = progress,
      unsungOpacity = layout.unsungOpacity,
    })
    if layout.fixed then
      return forceWidthColumn(label, width)
    end
    return label
  end

  local primary = makeLabel(main, {
    maxWidth = cap,
    color = mainColor,
    textAlign = align,
    fillRanges = fillRanges,
    fillProgress = progress,
    unsungOpacity = layout.unsungOpacity,
    fontSize = layout.primaryFontSize,
    fontWeight = "normal",
    baseline = "inkCentered",
  })
  local secondary = makeLabel(extra, {
    maxWidth = cap,
    color = "on_surface_variant",
    textAlign = align,
    fontSize = layout.extraFontSize,
    fontWeight = "normal",
    baseline = "inkCentered",
    opacity = layout.extraOpacity,
  })

  local props = {
    gap = layout.lineGap,
    justify = "center",
    padding = 0,
    paddingV = 0,
  }
  if layout.fixed then
    props.width = width
    props.minWidth = width
    props.align = "stretch"
    props.flexGrow = 1
  else
    props.align = align
  end
  return ui.column(props, { primary, secondary })
end

local function spacer(width)
  return ui.box({ width = width, height = 1, opacity = 0 })
end

local function statusDot(size, color, loading)
  return ui.box({
    width = size,
    height = size,
    radius = size / 2,
    fill = color,
    opacity = if loading then 0.55 else 1.0,
  })
end

-- ── Render ───────────────────────────────────────────────────────────────────

local lastRenderKey = ""

local function render()
  local layout = readLayout()

  if layout.hideWhenIdle and not snap.hasActiveTrack then
    if lastRenderKey ~= "hidden" then
      lastRenderKey = "hidden"
      barWidget.setVisible(false)
      barWidget.clearTooltip()
    end
    return
  end

  local main = mainText()
  local color = roleColor(snap.statusRole)
  local baseDot = statusDotSize()
  local dotSize = if layout.showExtra then math.max(5, math.floor(baseDot * 0.85 + 0.5)) else baseDot
  local textWidth, padL, padR = lyricColumnWidth(layout, dotSize)
  local fillRanges, progress = fillState()

  local renderKey = table.concat({
    main,
    layout.extraText,
    color,
    tostring(layout.showDot),
    tostring(layout.maxWidth),
    layout.widthMode,
    tostring(dotSize),
    tostring(layout.showExtra),
    tostring(layout.primaryFontSize),
    tostring(layout.extraFontSize),
    tostring(layout.lineGap),
    tostring(layout.extraOpacity),
    tostring(layout.unsungOpacity),
    tostring(padL),
    tostring(padR),
    layout.textAlign,
    tostring(snap.fetchState or ""),
    tostring(progress),
  }, "|")
  if renderKey == lastRenderKey then
    return
  end
  lastRenderKey = renderKey

  barWidget.setVisible(true)

  local children = {}
  if padL > 0 then
    table.insert(children, spacer(padL))
  end
  if layout.showDot then
    table.insert(children, statusDot(dotSize, color, snap.fetchState == "loading"))
  end
  table.insert(children, buildLyricColumn(main, layout.extraText, textWidth, layout, snap.fetchState, fillRanges, progress))
  if padR > 0 then
    table.insert(children, spacer(padR))
  end

  local container = if layout.vertical then ui.column else ui.row
  local rowProps = {
    gap = layout.rowGap,
    align = "center",
    justify = "start",
  }
  if layout.fixed and not layout.vertical then
    rowProps.width = layout.maxWidth
    rowProps.minWidth = layout.maxWidth
  end
  barWidget.render(container(rowProps, children))

  local rows = snap.tooltipRows
  if type(rows) == "table" and #rows > 0 then
    barWidget.setTooltip(rows)
  else
    barWidget.clearTooltip()
  end
end

noctalia.state.watch("snapshot", function(value)
  snap = if type(value) == "table" then value else {}
  render()
end)

-- Snapshot changes arrive through state.watch and settings changes through
-- onConfigChanged; the tick only drives the fill sweep while a line is playing.
function update()
  local sweeping = snap.anchorPlaying and fillState() ~= nil
  noctalia.setUpdateInterval(if sweeping then FILL_TICK_MS[cfgString("lyricFillFps", "60")] or 16 else IDLE_TICK_MS)
  if sweeping then
    render()
  end
end

function onConfigChanged()
  barThickness = readBarThickness()
  render()
end

function onRightClick()
  -- No toast: the status dot turns "searching" right away, which is feedback enough.
  noctalia.state.set("command", { op = "refresh", token = tostring(os.time()) })
end

function onIpc(event, _payload)
  if event == "refresh" then
    noctalia.state.set("command", { op = "refresh", token = tostring(os.time()) })
  end
end

barThickness = readBarThickness()
render()
