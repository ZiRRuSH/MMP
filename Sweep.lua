-- Color sweeps: bars that fill through a band of color, dark to bright, and divider
-- lines that glow in the middle. Each flavor has its own sweep; other colors get one
-- built from their accent and secondary.
local _, ns = ...
local style = ns.style

local sweep = {}
ns.sweep = sweep

local WHITE = "Interface\\Buttons\\WHITE8X8"
local TIP = { 1, 0.98, 0.949, 0.9 }

local SWEEPS = {
    ["Soulstone"] = "5A3AA8 7E57D6 A97FFA D080EC F277C6 FF7596 FF8E78 FFAA72 FFC87E FFE09C FFF3CF",
    ["Mali"] = "4D3373 8A6CC4 B898EE DBA3B4 F29E3B FFC46B FFE6B8",
    ["Jazz 92"] = "A8007C E700FF 8A4DFF 0095F2 00D0E0 00FFBB",
    ["Eldritch"] = "1F4F18 4A9A28 8FE63A B8EC52 D4F070 F4FFCC",
    ["Terminal"] = "0E4A24 1F8F4A 4CD97B 7FE0A0 A6FFBF E8FFF0",
    ["Amber CRT"] = "5A3200 B36A00 FFB000 FFC85C FFD98A FFF4DA",
    ["Rave 99"] = "C01A78 FF3FA4 B45CFF 4FA8FF 3FF0FF 7DFFA0 C6FF3F",
    ["Trance State"] = "3A2BB0 7A5CF0 B18CFF 7FA8FF 4FC3FF 8FE9FF E6FBFF",
    ["Midnight"] = "2F3F86 5273D0 7AA2F7 9A9EF7 BB9AF7 E2D4FF",
    ["Ember"] = "6A160A C23A18 FF5A2C FF8C42 FFB04E FFD166 FFF1C4",
    ["Graphite"] = "1F3550 2B6AA8 3D9CF0 8CC8FF BCD6EE E6E8EC",
    ["Rosewater"] = "6E2648 B8527E F28FB0 F6AEC4 FFD1DC FFF2F0",
}

local function parse(list)
    local stops = {}
    for hex in list:gmatch("%x%x%x%x%x%x") do
        stops[#stops + 1] = {
            tonumber(hex:sub(1, 2), 16) / 255,
            tonumber(hex:sub(3, 4), 16) / 255,
            tonumber(hex:sub(5, 6), 16) / 255,
        }
    end
    return stops
end

for name, list in pairs(SWEEPS) do
    SWEEPS[name] = parse(list)
end

local function mix(a, b, amount)
    return {
        a[1] + (b[1] - a[1]) * amount,
        a[2] + (b[2] - a[2]) * amount,
        a[3] + (b[3] - a[3]) * amount,
    }
end

local function scaled(color, amount)
    return { color[1] * amount, color[2] * amount, color[3] * amount }
end

-- The sweep for someone's own colors: dark accent up to a pale secondary.
function sweep.FromColors(accent, secondary)
    return {
        scaled(accent, 0.4),
        scaled(accent, 0.7),
        { accent[1], accent[2], accent[3] },
        mix(accent, secondary, 0.6),
        mix(secondary, { 1, 1, 1 }, 0.5),
    }
end

function sweep.Named(name)
    return SWEEPS[name]
end

-- A flavor is matched by its colors, the same way the Flavor tab names it.
function sweep.Colors()
    for _, preset in ipairs(style.presets) do
        if SWEEPS[preset.name] and style.ColorsMatch(preset.colors) then
            return SWEEPS[preset.name]
        end
    end
    return sweep.FromColors(style.Color("accent"), style.Color("secondary"))
end

function sweep.ColorAt(stops, at)
    at = math.max(0, math.min(1, at or 0))
    local position = at * (#stops - 1)
    local index = math.min(#stops - 1, math.floor(position) + 1)
    return mix(stops[index], stops[index + 1], position - (index - 1))
end

local function gradient(texture, from, to)
    local a1, a2 = from[4] or 1, to[4] or 1
    if CreateColor and pcall(texture.SetGradient, texture, "HORIZONTAL",
        CreateColor(from[1], from[2], from[3], a1), CreateColor(to[1], to[2], to[3], a2)) then
        return
    end
    if texture.SetGradientAlpha then
        texture:SetGradientAlpha("HORIZONTAL", from[1], from[2], from[3], a1, to[1], to[2], to[3], a2)
    end
end

local bars, lines = {}, {}

-- Bars

local function layoutBar(bar)
    local width = bar:GetWidth() or 0
    local count = #bar.pieces
    for index, piece in ipairs(bar.pieces) do
        piece:ClearAllPoints()
        piece:SetPoint("TOPLEFT", bar, "TOPLEFT", (index - 1) * width / count, 0)
        piece:SetPoint("BOTTOMLEFT", bar, "BOTTOMLEFT", (index - 1) * width / count, 0)
        piece:SetWidth(math.max(0.01, width / count))
    end
end

local function placeTip(bar)
    local width = (bar:GetWidth() or 0) * bar.fraction
    local shown = width >= 0.5
    bar.fill:SetShown(shown)
    bar.tip:SetShown(shown and not bar.plain)
    bar.glow:SetShown(shown and not bar.plain)
    if not shown then
        return
    end
    bar.fill:SetWidth(width)
    bar.tip:ClearAllPoints()
    bar.tip:SetPoint("CENTER", bar, "LEFT", width, 0)
    bar.glow:ClearAllPoints()
    bar.glow:SetPoint("CENTER", bar, "LEFT", width, 0)
    local color = sweep.ColorAt(bar.stops, bar.fraction)
    bar.glow:SetVertexColor(color[1], color[2], color[3], bar.glowAlpha)
end

local function paintBar(bar)
    local stops = sweep.Colors()
    local count = #stops - 1
    bar.stops = stops
    for index = #bar.pool + 1, count do
        local piece = bar.fill:CreateTexture(nil, "ARTWORK")
        piece:SetTexture(WHITE)
        bar.pool[index] = piece
    end
    bar.pieces = {}
    for index, piece in ipairs(bar.pool) do
        if index <= count then
            bar.pieces[index] = piece
            gradient(piece, stops[index], stops[index + 1])
            piece:Show()
        else
            piece:Hide()
        end
    end
    local track = bar.trackColor and bar.trackColor() or { 0.11, 0.08, 0.16, 1 }
    bar.track:SetColorTexture(track[1], track[2], track[3], track[4] or 1)
    layoutBar(bar)
    placeTip(bar)
end

-- The colors stay where they are; filling only uncovers more of them.
-- A glow size of 0 gives a plain strip with no tip or glow.
function sweep.Bar(parent, height, glowWidth, glowHeight, trackColor)
    local bar = CreateFrame("Frame", nil, parent)
    bar:SetHeight(height)
    bar.fraction = 0
    bar.plain = (glowWidth or 0) <= 0
    bar.glowAlpha = 0.45
    bar.trackColor = trackColor
    bar.track = bar:CreateTexture(nil, "BACKGROUND")
    bar.track:SetAllPoints()
    bar.glow = bar:CreateTexture(nil, "BORDER")
    bar.glow:SetTexture(style.MEDIA .. "glow")
    bar.glow:SetSize(glowWidth, glowHeight)
    bar.fill = CreateFrame("Frame", nil, bar)
    bar.fill:SetPoint("TOPLEFT")
    bar.fill:SetPoint("BOTTOMLEFT")
    bar.fill:SetWidth(1)
    bar.fill:SetClipsChildren(true)
    bar.pool, bar.pieces = {}, {}
    bar.cap = CreateFrame("Frame", nil, bar)
    bar.cap:SetAllPoints()
    bar.cap:SetFrameLevel(bar.fill:GetFrameLevel() + 1)
    bar.tip = bar.cap:CreateTexture(nil, "OVERLAY")
    bar.tip:SetSize(2, height)
    bar.tip:SetColorTexture(TIP[1], TIP[2], TIP[3], TIP[4])
    function bar:SetFraction(value)
        value = math.max(0, math.min(1, tonumber(value) or 0))
        if value == self.fraction and self.stops then
            return
        end
        self.fraction = value
        if self.stops then
            placeTip(self)
        end
    end
    bar:SetScript("OnSizeChanged", function(self)
        layoutBar(self)
        placeTip(self)
    end)
    bars[#bars + 1] = bar
    paintBar(bar)
    return bar
end

-- Lines

local function paintLine(line)
    local stops = sweep.Colors()
    local left, middle, right = sweep.ColorAt(stops, 0.2), sweep.ColorAt(stops, 0.5), sweep.ColorAt(stops, 0.8)
    gradient(line.left, { left[1], left[2], left[3], 0 }, { middle[1], middle[2], middle[3], line.alpha })
    gradient(line.right, { middle[1], middle[2], middle[3], line.alpha }, { right[1], right[2], right[3], 0 })
end

-- A 1px divider that glows in the sweep's colors and fades out at both ends.
function sweep.Line(parent, alpha)
    local line = CreateFrame("Frame", nil, parent)
    line:SetHeight(1)
    line.alpha = alpha or 0.4
    line.left = line:CreateTexture(nil, "ARTWORK")
    line.left:SetTexture(WHITE)
    line.left:SetPoint("TOPLEFT")
    line.left:SetPoint("BOTTOMRIGHT", line, "BOTTOM")
    line.right = line:CreateTexture(nil, "ARTWORK")
    line.right:SetTexture(WHITE)
    line.right:SetPoint("TOPLEFT", line, "TOP")
    line.right:SetPoint("BOTTOMRIGHT")
    lines[#lines + 1] = line
    paintLine(line)
    return line
end

style.OnApply(function()
    for _, bar in ipairs(bars) do
        paintBar(bar)
    end
    for _, line in ipairs(lines) do
        paintLine(line)
    end
end)
