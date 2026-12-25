--!nonstrict
-- Caiyun Weather declarative panel.

local snapshot = noctalia.state.get("weather") or {}
local panelOpen = false

local function tr(key, substitutions)
  return noctalia.tr(key, substitutions)
end

local function text(value, fallback)
  if value == nil then
    return fallback or "--"
  end
  local result = tostring(value)
  return result ~= "" and result or (fallback or "--")
end

local function list(value)
  return type(value) == "table" and value or {}
end

local function clamp(value, low, high)
  local numberValue = tonumber(value) or low
  return math.max(low, math.min(high, numberValue))
end

local function card(children, props)
  local options = {
    gap = 8,
    padding = 12,
    radius = 14,
    fill = "surface_variant/0.45",
    align = "stretch",
  }
  if type(props) == "table" then
    for key, value in pairs(props) do
      options[key] = value
    end
  end
  return ui.column(options, children)
end

local function sectionTitle(title, glyph)
  local children = {}
  if glyph ~= nil then
    table.insert(children, ui.glyph({ name = glyph, size = 16, color = "primary" }))
  end
  table.insert(children, ui.label({
    text = title,
    fontSize = 15,
    fontWeight = "bold",
    color = "on_surface",
    flexGrow = 1,
  }))
  return ui.row({ align = "center", gap = 8 }, children)
end

local function metricCell(title, value, glyph)
  return card({
    ui.row({ align = "center", gap = 5 }, {
      ui.glyph({ name = glyph, size = 13, color = "on_surface_variant" }),
      ui.label({ text = title, fontSize = 11, color = "on_surface_variant", maxLines = 1, flexGrow = 1 }),
    }),
    ui.label({ text = value, fontSize = 14, fontWeight = "bold", color = "on_surface", maxLines = 1 }),
  }, {
    gap = 4,
    padding = 10,
    radius = 12,
    flexGrow = 1,
  })
end

local function grid(cells, columns)
  local rows = {}
  for index = 1, #cells, columns do
    local row = {}
    -- A short last row stretches its cells to fill the width.
    for offset = 0, math.min(columns, #cells - index + 1) - 1 do
      table.insert(row, cells[index + offset])
    end
    table.insert(rows, ui.row({ gap = 8, align = "stretch" }, row))
  end
  return ui.column({ gap = 8, align = "stretch" }, rows)
end

local function locationText()
  if text(snapshot.locationName, "") ~= "" then
    return snapshot.locationName
  end
  if type(snapshot.latitude) == "number" and type(snapshot.longitude) == "number" then
    return string.format("%.3f, %.3f", snapshot.latitude, snapshot.longitude)
  end
  return tr("weather.title")
end

local function header()
  local loading = text(snapshot.status, "unconfigured") == "loading"
  local subtitle = tr("weather.footer.source")
  if text(snapshot.updatedTime, "--:--") ~= "--:--" then
    subtitle = tr("weather.footer.updated", { time = snapshot.updatedTime, source = subtitle })
  end
  return ui.row({ align = "center", gap = 8 }, {
    ui.column({ gap = 2, flexGrow = 1 }, {
      ui.label({ text = locationText(), fontSize = 17, fontWeight = "bold", color = "on_surface", maxLines = 1 }),
      ui.label({ text = subtitle, fontSize = 11, color = "on_surface_variant" }),
    }),
    ui.button({
      glyph = loading and "loader-2" or "refresh",
      variant = "ghost",
      tooltip = loading and tr("weather.status.loading") or tr("weather.actions.refresh"),
      enabled = not loading,
      onClick = "onRefreshClicked",
    }),
    ui.button({ glyph = "close", variant = "ghost", tooltip = tr("weather.actions.close"), onClick = "onCloseClicked" }),
  })
end

local function statusBanner()
  if text(snapshot.status, "unconfigured") == "loading" then
    return nil
  end
  if snapshot.error ~= nil and text(snapshot.error, "") ~= "" then
    return card({
      ui.row({ align = "center", gap = 8 }, {
        ui.glyph({ name = "alert-triangle", size = 16, color = "error" }),
        ui.label({ text = snapshot.error, color = "error", maxLines = 2, flexGrow = 1 }),
      }),
    }, { padding = 10, fill = "error/0.12" })
  end
  if snapshot.stale == true then
    return card({
      ui.row({ align = "center", gap = 8 }, {
        ui.glyph({ name = "clock-exclamation", size = 15, color = "secondary" }),
        ui.label({ text = tr("weather.status.stale"), color = "on_surface_variant", flexGrow = 1 }),
      }),
    }, { padding = 10, fill = "secondary/0.12" })
  end
  return nil
end

local function setupNotice()
  local invalid = snapshot.status == "error" and snapshot.error == "invalid_coordinates"
  local title = invalid and tr("weather.setup.invalid_title") or tr("weather.setup.title")
  local description = invalid and tr("weather.setup.invalid_description") or tr("weather.setup.description")
  return card({
    ui.glyph({ name = invalid and "map-pin-off" or "map-pin", size = 42, color = "primary" }),
    ui.label({ text = title, fontSize = 17, fontWeight = "bold", color = "on_surface", textAlign = "center" }),
    ui.label({ text = description, color = "on_surface_variant", maxLines = 4, textAlign = "center" }),
    ui.label({ text = tr("weather.setup.path"), color = "on_surface_variant", fontSize = 12, textAlign = "center" }),
  }, {
    padding = 24,
    align = "center",
    fill = "surface_variant/0.55",
  })
end

local function currentSection()
  local current = type(snapshot.current) == "table" and snapshot.current or {}
  return card({
    ui.row({ align = "center", gap = 14 }, {
      ui.glyph({ name = text(current.icon, "cloud"), size = 52, color = "primary" }),
      ui.column({ gap = 3, flexGrow = 1 }, {
        ui.label({ text = text(current.condition, tr("weather.status.unavailable")), fontSize = 17, fontWeight = "bold", color = "on_surface" }),
        ui.label({ text = tr("weather.feels_like", { value = text(current.apparentTemperatureText) }), color = "on_surface_variant" }),
      }),
      ui.label({ text = text(current.temperatureText), fontSize = 34, fontWeight = "bold", color = "on_surface" }),
    }),
    ui.label({
      text = text(snapshot.nowcast and snapshot.nowcast.description, tr("weather.nowcast.none")),
      color = "on_surface_variant",
      maxLines = 3,
    }),
  }, {
    padding = 16,
    fill = "primary/0.10",
    border = "primary/0.28",
    borderWidth = 1,
  })
end

local function currentMetricsSection()
  local current = type(snapshot.current) == "table" and snapshot.current or {}
  return grid({
    metricCell(tr("weather.metrics.humidity"), text(current.humidityText), "droplets"),
    metricCell(tr("weather.metrics.wind"), text(current.windDirectionText) .. " " .. text(current.windSpeedText), "wind"),
    metricCell(tr("weather.metrics.visibility"), text(current.visibilityText), "eye"),
    metricCell(tr("weather.metrics.pressure"), text(current.pressureText), "gauge"),
    metricCell(tr("weather.metrics.clouds"), text(current.cloudrateText), "cloud"),
    metricCell(tr("weather.metrics.dewpoint"), text(current.dewpointText), "thermometer"),
  }, 3)
end

local function axisLabels(values)
  local labels = {}
  for _, value in ipairs(values) do
    table.insert(labels, ui.label({ text = text(value), fontSize = 10, color = "on_surface_variant" }))
  end
  return ui.row({ justify = "space_between" }, labels)
end

local function nowcastSection()
  local nowcast = type(snapshot.nowcast) == "table" and snapshot.nowcast or {}
  local values = list(nowcast.precipitation)
  if #values <= 1 then
    return nil
  end

  local children = {
    sectionTitle(tr("weather.sections.nowcast"), "cloud-rain"),
    ui.label({ text = tr("weather.nowcast.chart"), fontSize = 11, color = "on_surface_variant" }),
    ui.graph({ values = values, height = 58, color = "secondary", fillOpacity = 0.22, lineWidth = 2 }),
  }
  local timeline = list(nowcast.timeline)
  if #timeline > 1 then
    table.insert(children, axisLabels(timeline))
  end
  return ui.column({ gap = 10, align = "stretch" }, children)
end

local hoveredHour = nil

local function hourlyGraphCaption()
  local point = hoveredHour ~= nil and list(snapshot.hourlyPoints)[hoveredHour] or nil
  if type(point) == "table" then
    return ui.label({
      text = tr("weather.hourly.point", {
        time = text(point.time),
        temperature = text(point.temperatureText),
        rain = text(point.rainProbabilityText),
      }),
      fontSize = 11,
      fontWeight = "bold",
      color = "on_surface",
    })
  end
  return ui.row({ align = "center", gap = 6 }, {
    ui.box({ width = 10, height = 3, radius = 2, fill = "primary" }),
    ui.label({ text = tr("weather.hourly.temperature"), fontSize = 11, color = "on_surface_variant" }),
    ui.box({ width = 10, height = 3, radius = 2, fill = "tertiary" }),
    ui.label({ text = tr("weather.hourly.rain"), fontSize = 11, color = "on_surface_variant" }),
    ui.spacer({ flexGrow = 1 }),
    ui.label({ text = tr("weather.hourly.chart"), fontSize = 11, color = "on_surface_variant" }),
  })
end

local function hourlySection()
  local hourly = list(snapshot.hourly)
  if #hourly == 0 then
    return nil
  end

  local cards = {}
  for index = 1, math.min(6, #hourly) do
    local item = hourly[index]
    table.insert(cards, ui.column({
      key = "hour-" .. tostring(index),
      flexGrow = 1,

      padding = 8,
      gap = 6,
      radius = 12,
      fill = index == 1 and "primary/0.16" or "surface_variant/0.45",
      align = "center",
    }, {
      ui.label({ text = index == 1 and tr("weather.nowcast.now") or text(item.time), fontSize = 10, color = "on_surface_variant", maxLines = 1 }),
      ui.glyph({ name = text(item.icon, "cloud"), size = 20, color = "primary" }),
      ui.label({ text = text(item.temperatureText), fontSize = 14, fontWeight = "bold", color = "on_surface" }),
      ui.label({ text = text(item.rainProbabilityText), fontSize = 10, color = "secondary" }),
    }))
  end

  local children = {
    sectionTitle(tr("weather.sections.hourly"), "clock"),
    ui.row({ gap = 6, align = "stretch" }, cards),
  }
  local graph = list(snapshot.hourlyGraph)
  if #graph > 1 then
    local rain = list(snapshot.hourlyRainGraph)
    table.insert(children, hourlyGraphCaption())
    table.insert(children, ui.graph({
      values = graph,
      values2 = #rain == #graph and rain or nil,
      height = 60,
      color = "primary",
      color2 = "tertiary",
      fillOpacity = 0.18,
      lineWidth = 2,
      onPointerMove = "onHourlyGraphMove",
      onPointerLeave = "onHourlyGraphLeave",
    }))
    local graphLabels = list(snapshot.hourlyGraphLabels)
    if #graphLabels > 1 then
      table.insert(children, axisLabels(graphLabels))
    end
  end
  return ui.column({ gap = 10, align = "stretch" }, children)
end

-- One shared scale for all days, so the bars compare across the week.
local function temperatureBar(item, low, high)
  local minValue = tonumber(item.temperatureMin)
  local maxValue = tonumber(item.temperatureMax)
  local span = high - low
  local children = {}
  if minValue ~= nil and maxValue ~= nil and span > 0 then
    children = {
      ui.spacer({ flexGrow = (minValue - low) / span }),
      ui.box({ flexGrow = math.max(0.04, (maxValue - minValue) / span), height = 6, radius = 3, fill = "primary" }),
      ui.spacer({ flexGrow = (high - maxValue) / span }),
    }
  end
  return ui.row({ flexGrow = 1, height = 6, radius = 3, fill = "surface_variant", align = "center" }, children)
end

-- Labels ignore width, so fixed columns wrap them in a sized column.
local function fixed(width, align, child)
  return ui.column({ width = width, minWidth = width, align = align, justify = "center" }, { child })
end

local function dailySection()
  local daily = list(snapshot.daily)
  if #daily == 0 then
    return nil
  end

  local low, high = math.huge, -math.huge
  for _, item in ipairs(daily) do
    low = math.min(low, tonumber(item.temperatureMin) or low)
    high = math.max(high, tonumber(item.temperatureMax) or high)
  end

  local rows = {}
  for index, item in ipairs(daily) do
    table.insert(rows, ui.row({
      key = "day-" .. tostring(index),
      gap = 10,
      paddingH = 12,
      paddingV = 8,
      radius = 12,
      fill = "surface_variant/0.38",
      align = "center",
    }, {
      fixed(44, "start", ui.label({
        text = text(item.dateText),
        maxLines = 1,
        fontWeight = index == 1 and "bold" or "normal",
        color = "on_surface",
      })),
      ui.glyph({ name = text(item.icon, "cloud"), size = 20, color = "primary" }),
      ui.column({ gap = 1, width = 84, minWidth = 84 }, {
        ui.label({ text = text(item.condition), maxLines = 1, color = "on_surface" }),
        ui.label({ text = tr("weather.daily.rain", { value = text(item.rainProbabilityText) }), fontSize = 10, color = "on_surface_variant" }),
      }),
      fixed(30, "end", ui.label({ text = text(item.temperatureMinText), color = "on_surface_variant" })),
      temperatureBar(item, low, high),
      fixed(30, "end", ui.label({ text = text(item.temperatureMaxText), fontWeight = "bold", color = "on_surface" })),
    }))
  end

  return ui.column({ gap = 10, align = "stretch" }, {
    sectionTitle(tr("weather.sections.daily"), "calendar"),
    ui.column({ gap = 6, align = "stretch" }, rows),
  })
end

local function aqiColor(aqi)
  local value = tonumber(aqi) or 0
  if value <= 50 then
    return "primary"
  elseif value <= 100 then
    return "secondary"
  elseif value <= 150 then
    return "tertiary"
  end
  return "error"
end

local function airAndSunSection()
  local air = type(snapshot.airQuality) == "table" and snapshot.airQuality or {}
  local astronomy = type(snapshot.astronomy) == "table" and snapshot.astronomy or {}
  local cells = {}

  if air.aqi ~= nil or air.pm25 ~= nil or air.pm10 ~= nil then
    local color = aqiColor(air.aqi)
    table.insert(cells, card({
      ui.row({ align = "center", gap = 6 }, {
        ui.glyph({ name = "leaf", size = 15, color = color }),
        ui.label({ text = tr("weather.metrics.aqi"), fontSize = 11, color = "on_surface_variant", flexGrow = 1 }),
        ui.label({ text = text(air.aqiText, "--"), fontSize = 11, fontWeight = "bold", color = color }),
      }),
      ui.label({ text = text(air.aqi), fontSize = 24, fontWeight = "bold", color = color }),
      ui.progress({ progress = clamp((tonumber(air.aqi) or 0) / 300, 0, 1), height = 5, fill = color, track = "surface_variant" }),
      ui.label({
        text = tr("weather.pollutants.pm25") .. " " .. text(air.pm25) .. " · " .. tr("weather.pollutants.pm10") .. " " .. text(air.pm10),
        fontSize = 10,
        color = "on_surface_variant",
      }),
    }, { flexGrow = 1 }))
  end

  local function sunRow(glyph, label, value)
    return ui.row({ align = "center", gap = 8 }, {
      ui.glyph({ name = glyph, size = 18, color = "tertiary" }),
      ui.label({ text = label, color = "on_surface_variant", flexGrow = 1 }),
      ui.label({ text = text(value), fontSize = 15, fontWeight = "bold", color = "on_surface" }),
    })
  end
  table.insert(cells, card({
    sunRow("sunrise", tr("weather.metrics.sunrise"), astronomy.sunrise),
    ui.separator({ color = "outline_variant/0.5" }),
    sunRow("sunset", tr("weather.metrics.sunset"), astronomy.sunset),
  }, { flexGrow = 1, justify = "center", gap = 10 }))

  return ui.column({ gap = 10, align = "stretch" }, {
    sectionTitle(tr("weather.sections.air_quality"), "wind"),
    ui.row({ gap = 8, align = "stretch" }, cells),
  })
end

local LIFE_INDEX = {
  { key = "ultraviolet", label = "weather.life.ultraviolet", glyph = "sun" },
  { key = "comfort", label = "weather.life.comfort", glyph = "mood-happy" },
  { key = "dressing", label = "weather.life.dressing", glyph = "shirt" },
  { key = "carWashing", label = "weather.life.car_washing", glyph = "car" },
  { key = "coldRisk", label = "weather.life.cold_risk", glyph = "virus" },
  { key = "allergy", label = "weather.life.allergy", glyph = "flower" },
}

local function lifeIndexSection()
  local life = type(snapshot.lifeIndex) == "table" and snapshot.lifeIndex or {}
  local cells = {}
  for _, definition in ipairs(LIFE_INDEX) do
    local item = life[definition.key]
    if type(item) == "table" and text(item.desc, "") ~= "" then
      table.insert(cells, metricCell(tr(definition.label), text(item.desc), definition.glyph))
    end
  end
  if #cells == 0 then
    return nil
  end
  return ui.column({ gap = 10, align = "stretch" }, {
    sectionTitle(tr("weather.sections.life"), "heart"),
    grid(cells, 3),
  })
end

-- Alert code suffix: 01 blue, 02 yellow, 03 orange, 04 red.
local ALERT_COLORS = { "#3B82F6", "#EAB308", "#F97316", "#EF4444" }

local function alertsSection()
  local alerts = list(snapshot.alerts)
  if #alerts == 0 then
    return nil
  end
  local cards = {}
  for index, item in ipairs(alerts) do
    local hex = ALERT_COLORS[tonumber(item.level) or 0]
    local color = hex or "error"
    table.insert(cards, card({
      ui.row({ align = "center", gap = 7 }, {
        ui.glyph({ name = "alert-triangle", size = 16, color = color }),
        ui.label({ text = text(item.title, tr("weather.alert")), fontWeight = "bold", color = "on_surface", maxLines = 2, flexGrow = 1 }),
      }),
      ui.label({ text = text(item.text), color = "on_surface_variant", maxLines = 4 }),
    }, {
      key = "alert-" .. tostring(index),
      fill = hex and (hex .. "1F") or "error/0.12",
      border = hex and (hex .. "73") or "error/0.45",
      borderWidth = 1,
    }))
  end
  return ui.column({ gap = 8, align = "stretch" }, cards)
end

local function emptyStateNotice()
  local loading = snapshot.status == "loading"
  return card({
    ui.glyph({ name = loading and "loader-2" or "cloud-off", size = 42, color = loading and "primary" or "error" }),
    ui.label({
      text = loading and tr("weather.status.loading") or tr("weather.errors.title"),
      fontSize = 17,
      fontWeight = "bold",
      color = "on_surface",
      textAlign = "center",
    }),
    ui.label({
      text = loading and tr("weather.status.loading_description") or text(snapshot.error, tr("weather.errors.request_failed")),
      color = "on_surface_variant",
      maxLines = 4,
      textAlign = "center",
    }),
    ui.button({ text = tr("weather.actions.refresh"), variant = "primary", onClick = "onRefreshClicked" }),
  }, {
    padding = 24,
    align = "center",
    fill = loading and "primary/0.10" or "error/0.10",
  })
end

local function render()
  local status = text(snapshot.status, "unconfigured")
  local body = {}

  if status == "unconfigured" or snapshot.error == "invalid_coordinates" then
    table.insert(body, setupNotice())
  elseif type(snapshot.current) ~= "table" or snapshot.current.temperature == nil then
    table.insert(body, emptyStateNotice())
  else
    -- Optional sections return nil; `or false` keeps the array dense for ipairs.
    for _, section in ipairs({
      statusBanner() or false,
      currentSection(),
      alertsSection() or false,
      currentMetricsSection(),
      nowcastSection() or false,
      hourlySection() or false,
      dailySection() or false,
      airAndSunSection(),
      lifeIndexSection() or false,
    }) do
      if section then
        table.insert(body, section)
      end
    end
  end

  panel.render(ui.column({ flexGrow = 1, gap = 14, align = "stretch" }, {
    header(),
    ui.scroll({ flexGrow = 1, gap = 14, align = "stretch" }, body),
  }))
end

noctalia.state.watch("weather", function(value)
  snapshot = type(value) == "table" and value or {}
  if panelOpen then
    render()
  end
end)

function onOpen(_context)
  panelOpen = true
  hoveredHour = nil
  render()
end

function onHourlyGraphMove(normX)
  local count = #list(snapshot.hourlyPoints)
  if count == 0 then
    return
  end
  local index = math.floor((tonumber(normX) or 0) * count) + 1
  index = math.max(1, math.min(count, index))
  if index ~= hoveredHour then
    hoveredHour = index
    render()
  end
end

function onHourlyGraphLeave()
  if hoveredHour ~= nil then
    hoveredHour = nil
    render()
  end
end

function onClose()
  panelOpen = false
end

function onCloseClicked()
  panel.close()
end

function onRefreshClicked()
  noctalia.state.set("weather-command", {
    op = "refresh",
    token = tostring(os.time()),
  })
end

function onIpc(event, _payload)
  if event == "refresh" then
    onRefreshClicked()
  end
end
