-- MaliMusicPlayer

local VERSION
do
    local getMetadata = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
    VERSION = getMetadata and getMetadata("MaliMusicPlayer", "Version") or "?"
end
local style = select(2, ...).style
style.Configure({
    colorNames = {
        { key = "background", label = "Background" },
        { key = "border", label = "Border" },
        { key = "accent", label = "Accent (active tab, progress)" },
        { key = "highlight", label = "Hover" },
        { key = "selection", label = "Playing track" },
        { key = "secondary", label = "Open place (Game Music)" },
    },
})
local maliUpdate, maliSyncVolume, currentTab, layout

-- State

-- tracks holds your MP3s first (1..mp3Count), then the game music. Game tracks are added
-- place by place, so every place is a first..last range of indexes. The same game track
-- can sit in more than one place (a shared theme, for example); each copy is its own entry.
-- Your MP3s come from the MaliMusic add-on, which loads after this one, so they are
-- slotted in at PLAYER_LOGIN.
local tracks = {}
local mp3Count = 0

local gameCategories = {}  -- { name, key, places = { { name, key, first, last } } }
local gamePlaces = {}      -- flat list of every place, for lookups
-- The game music catalog lists WoW Forever's music files; other clients number their music
-- differently, so the Game Music tab is only filled in on Forever (interface 16xxx).
local catalog = MaliMusicPlayerGameMusic
local clientInterface = select(4, GetBuildInfo()) or 0
catalog = (clientInterface >= 16000 and clientInterface < 20000) and catalog or nil
if type(catalog) == "table" and type(catalog.categories) == "table" then
    for _, sourceCategory in ipairs(catalog.categories) do
        local category = { name = sourceCategory.name or "Other", places = {} }
        category.key = category.name
        for _, sourcePlace in ipairs(sourceCategory.places or {}) do
            local place = { name = sourcePlace.name or "Other", category = category, first = #tracks + 1 }
            place.key = category.key .. "/" .. place.name
            for _, entry in ipairs(sourcePlace.tracks or {}) do
                if entry.id then
                    tracks[#tracks + 1] = { title = entry.title or tostring(entry.id), fileDataID = entry.id,
                        duration = tonumber(entry.seconds), place = place }
                end
            end
            place.last = #tracks
            if place.last >= place.first then
                category.places[#category.places + 1] = place
                gamePlaces[#gamePlaces + 1] = place
            end
        end
        if #category.places > 0 then
            gameCategories[#gameCategories + 1] = category
        end
    end
end

local browseGame = false
local gameMonitor = { status = C_Sound and C_Sound.IsPlaying }
function gameMonitor.duration(track)
    local samples = MaliMusicPlayerDB and MaliMusicPlayerDB.gameDurations
    return (track.fileDataID and samples and samples[track.fileDataID]) or track.duration or 0
end
local histories = { mp3 = { position = 0 }, game = { position = 0 } }
local retryTrack, retryPosition, playbackStatus
local menuShuffle, menuRepeat
local diagnosticLog = {}
local rebuild

local function sourceOf(index)
    return index > mp3Count and "game" or "mp3"
end
local db, current, selected, started = nil, nil, 1, 0
local playing, loading, soundHandle = false, false, nil
local diagnostics = false
local refresh, play, advance, sync, setCompact, togglePlayer, showTab, syncVolume
local filtered, rows, compactButtons = {}, {}, {}
local VISIBLE_ROWS, ROW_HEIGHT = 18, 26
local visibleRows = VISIBLE_ROWS
local PLAYING_MARK = "  |cff70cfff(playing)|r"
local MIN_VOLUME_PERCENT = 0.1

-- Utilities

local function say(message)
    print("|cff70cfffMaliMusicPlayer:|r " .. message)
end

local function trace(message)
    diagnosticLog[#diagnosticLog + 1] = message
    if #diagnosticLog > 100 then
        table.remove(diagnosticLog, 1)
    end
    if diagnostics then
        say("[audio] " .. message)
    end
end

local function safe(value)
    return (tostring(value or ""):gsub("|", "||"))
end

local function label(track)
    local artist = track.artist and track.artist ~= "" and track.artist .. " - " or ""
    return artist .. (track.title or "Untitled")
end

local function rememberSelection(index)
    if not tracks[index] then
        return
    end
    selected = index
    if db then
        local track = tracks[index]
        if track.path then
            db.selectedTrackPath = track.path
            db.selectedGameTrack = nil
        elseif track.place then
            db.selectedGameTrack = track.place.key .. "#" .. track.fileDataID
        end
    end
end

local function restoreSelection()
    selected = 1
    if db and type(db.selectedGameTrack) == "string" then
        for index = mp3Count + 1, #tracks do
            local track = tracks[index]
            if track.place.key .. "#" .. track.fileDataID == db.selectedGameTrack then
                selected = index
                return
            end
        end
        db.selectedGameTrack = nil
    end
    if db and type(db.selectedTrackPath) == "string" then
        for index, track in ipairs(tracks) do
            if track.path and track.path == db.selectedTrackPath then
                selected = index
                break
            end
        end
    end
    if db then
        db.selectedTrackPath = tracks[selected] and tracks[selected].path or nil
    end
end

local function musicVolume()
    return math.max(0, math.min(1, tonumber(GetCVar("Sound_MusicVolume")) or 0))
end

local function sliderPercent(value)
    value = tonumber(value) or MIN_VOLUME_PERCENT
    if value <= MIN_VOLUME_PERCENT then
        return MIN_VOLUME_PERCENT
    end
    return math.max(1, math.min(100, math.floor(value + 0.5)))
end

local function percentText(value)
    return (string.format("%.1f", value):gsub("%.0$", ""))
end

local function setMusicVolumePercent(value)
    local percent = sliderPercent(value)
    SetCVar("Sound_MusicVolume", percent / 100)
    trace("Volume: " .. percentText(percent) .. "%; CVar=" .. musicVolume())
    if syncVolume then
        syncVolume()
    end
end

local function clock(value)
    value = math.max(0, math.floor(value or 0))
    if value >= 3600 then
        return string.format("%d:%02d:%02d", math.floor(value / 3600), math.floor(value / 60) % 60, value % 60)
    end
    return string.format("%d:%02d", math.floor(value / 60), value % 60)
end

local function opacity(value, minimum, default)
    return math.max(minimum, math.min(1, tonumber(value) or default))
end

local function stopHandle()
    if soundHandle then
        StopSound(soundHandle)
        soundHandle = nil
    end
end

local function font(parent, template, x, y, width)
    local text = parent:CreateFontString(nil, "OVERLAY", template)
    text:SetPoint("TOPLEFT", x, y)
    text:SetWidth(width)
    text:SetJustifyH("LEFT")
    return text
end

local function button(parent, caption, x, y, width, callback)
    local control = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    control:SetPoint("TOPLEFT", x, y)
    control:SetSize(width, 24)
    control:SetText(caption)
    control:SetScript("OnClick", callback)
    return style.Button(control)
end

local function restorePosition(frame, key)
    local position = db and db[key]
    if type(position) == "table" and position[1] and position[2]
        and type(position[3]) == "number" and type(position[4]) == "number" then
        frame:ClearAllPoints()
        frame:SetPoint(position[1], UIParent, position[2], position[3], position[4])
    end
end

local function savePosition(frame, key)
    frame:StopMovingOrSizing()
    if db then
        local point, _, relativePoint, x, y = frame:GetPoint()
        db[key] = { point, relativePoint, x, y }
    end
end

-- Full Player

local f = CreateFrame("Frame", "MaliMusicPlayerFrame", UIParent, "BasicFrameTemplateWithInset")
f:SetSize(610, 700)
f:SetPoint("CENTER")
f:SetMovable(true)
f:EnableMouse(true)
f:SetClampedToScreen(true)
f:RegisterForDrag("LeftButton")
f:SetScript("OnDragStart", f.StartMoving)
f:SetScript("OnDragStop", function(self)
    savePosition(self, "position")
end)
f.TitleText:SetText("MaliMusicPlayer")
f:Hide()

-- Mali Style draws a flat panel over BasicFrameTemplateWithInset; the template's art,
-- title and buttons stay hidden (the Mali header has its own close button).
do
    for _, region in ipairs({ f:GetRegions() }) do
        region:Hide()
    end
    for _, child in ipairs({ f:GetChildren() }) do
        child:Hide()
    end
    f.header = style.Font(f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge"), 14, "medium")
    f.header:SetPoint("TOPLEFT", 22, -15)
    f.header:SetText("MaliMusicPlayer")
    style.Panel(f)
end
table.insert(UISpecialFrames, "MaliMusicPlayerFrame")

local library = CreateFrame("Frame", nil, f)
library:SetAllPoints()
local settings = CreateFrame("Frame", nil, f)
settings:SetAllPoints()
settings:Hide()
local help = CreateFrame("Frame", nil, f)
help:SetAllPoints()
help:Hide()
local flavor = CreateFrame("Frame", nil, f)
flavor:SetAllPoints()
flavor:Hide()

-- Tabs

local tabs = {}

-- Each tab is as wide as its word, so the underline sits under the word alone.
local TAB_PAD, TAB_GAP = 12, 14

local function fitTab(tab)
    local width = tab:GetFontString() and tab:GetFontString():GetStringWidth() or 0
    if width and width > 4 then
        tab:SetWidth(math.ceil(width) + TAB_PAD)
    end
end

local function makeTab(index, key, caption, width)
    local tab = CreateFrame("Button", nil, f)
    tab:SetSize(width + TAB_PAD, 42)
    tab:SetFrameLevel(math.max(library:GetFrameLevel(), settings:GetFrameLevel()) + 5)
    tab:EnableMouse(true)
    if index == 1 then
        tab:SetPoint("TOPLEFT", f, "TOPLEFT", 22 - TAB_PAD / 2, -126)
    else
        tab:SetPoint("TOPLEFT", tabs[index - 1], "TOPRIGHT", TAB_GAP, 0)
    end
    tab:SetFontString(tab:CreateFontString(nil, "OVERLAY", "GameFontNormal"))
    tab:SetText(caption)
    tab:SetScript("OnClick", function()
        showTab(key)
    end)
    tab.key = key
    tabs[index] = tab
    style.Tab(tab)
end

makeTab(1, "library", "Library", 41)
makeTab(2, "game", "Game Music", 72)
makeTab(3, "settings", "Settings", 47)
makeTab(4, "flavor", "Flavor", 36)
makeTab(5, "help", "Help", 27)

showTab = function(which)
    currentTab = which
    if f.onTabShown then
        f.onTabShown(which)
    end
    local showLibrary = which == "library" or which == "game"
    library:SetShown(showLibrary)
    if showLibrary then
        browseGame = which == "game"
        if rebuild then
            rebuild()
        end
    end
    for name, content in pairs({ settings = settings, flavor = flavor, help = help }) do
        local holder = content.view or content
        holder:SetShown(which == name)
    end
    for _, tab in ipairs(tabs) do
        local active = tab.key == which
        tab:Show()
        fitTab(tab)
        style.SetButtonActive(tab, active)
    end
end

-- Library Controls

local search = CreateFrame("EditBox", nil, library, "InputBoxTemplate")
search:SetPoint("TOPLEFT", 22, -182)
search:SetPoint("RIGHT", library, "RIGHT", -22, 0)
search:SetHeight(30)
search:SetAutoFocus(false)
search:SetMaxLetters(150)
search:SetScript("OnEscapePressed", function(self)
    self:ClearFocus()
end)
search:SetScript("OnEnterPressed", function(self)
    self:ClearFocus()
end)

local resultCount = style.Font(font(library, "GameFontNormalSmall", 477, -224, 160), 11)
resultCount:ClearAllPoints()
resultCount:SetPoint("TOPRIGHT", library, "TOPRIGHT", -22, -224)
resultCount:SetJustifyH("RIGHT")
resultCount:SetText("0 tracks")
local listLabel = style.Font(font(library, "GameFontNormalSmall", 22, -224, 240), 11)
listLabel:SetText("Your library")
style.EditBox(search, "Search tracks, places, categories", true)
library.gameNote = style.Font(library:CreateFontString(nil, "OVERLAY", "GameFontHighlight"), 13)
library.gameNote:SetPoint("TOPLEFT", 22, -250)
library.gameNote:SetPoint("RIGHT", -40, 0)
library.gameNote:SetJustifyH("LEFT")
library.gameNote:SetSpacing(4)
library.gameNote:SetText("Game Music is built for WoW Forever for now, so it isn't available in this version of the game.\n\n"
    .. "Your MP3 library works as usual on the Library tab.")
library.gameNote:Hide()
library.musicNote = style.Font(library:CreateFontString(nil, "OVERLAY", "GameFontHighlight"), 13)
library.musicNote:SetPoint("TOPLEFT", 22, -250)
library.musicNote:SetPoint("RIGHT", -40, 0)
library.musicNote:SetJustifyH("LEFT")
library.musicNote:SetSpacing(4)
library.musicNote:Hide()

local scroll = CreateFrame("ScrollFrame", "MaliMusicPlayerScroll", library, "FauxScrollFrameTemplate")
scroll:SetPoint("TOPLEFT", 22, -242)
scroll:SetPoint("BOTTOMRIGHT", -22, 74)

local function rowClick(self)
    local entry = self.track
    if type(entry) == "table" then
        -- Category or place header: open / close it.
        if db then
            db.gameExpanded = db.gameExpanded or {}
            db.gameExpanded[entry.key] = not db.gameExpanded[entry.key] or nil
            rebuild(true)
        end
    elseif entry then
        play(entry, nil, true)
    end
end

-- Rows are made on demand, so a taller window simply shows more of them.
local function getRow(index)
    if rows[index] then
        return rows[index]
    end
    local row = CreateFrame("Button", nil, library)
    row:SetPoint("TOPLEFT", scroll, "TOPLEFT", 0, -(index - 1) * ROW_HEIGHT)
    row:SetPoint("RIGHT", scroll, "RIGHT", -3, 0)
    row:SetHeight(ROW_HEIGHT)
    row.hover = row:CreateTexture(nil, "HIGHLIGHT")
    row.hover:SetAllPoints()
    row.hover:SetColorTexture(1, 1, 1, 0.03)
    row.chevron = row:CreateTexture(nil, "ARTWORK")
    row.chevron:SetSize(12, 12)
    row.chevron:Hide()
    row.speaker = row:CreateTexture(nil, "ARTWORK")
    row.speaker:SetSize(13, 13)
    row.speaker:SetTexture(style.Icon("volume"))
    row.speaker:Hide()
    row.title = style.Font(row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"), 12)
    row.title:SetPoint("RIGHT", -70, 0)
    row.title:SetJustifyH("LEFT")
    row.title:SetWordWrap(false)
    row.duration = style.Font(row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"), 11)
    row.duration:SetPoint("RIGHT", -4, 0)
    row.header = row:CreateTexture(nil, "BACKGROUND")
    row.header:SetAllPoints()
    row.header:Hide()
    row.edge = row:CreateTexture(nil, "BORDER")
    row.edge:SetPoint("TOPLEFT")
    row.edge:SetPoint("BOTTOMLEFT")
    row.edge:SetWidth(2)
    row.edge:Hide()
    row:SetScript("OnClick", rowClick)
    rows[index] = row
    style.ApplyFont(row.title)
    style.ApplyFont(row.duration)
    return row
end

for index = 1, VISIBLE_ROWS do
    getRow(index)
end
style.Scroll(scroll)

-- Compact Player

local compact = CreateFrame("Frame", "MaliMusicPlayerCompact", UIParent)
style.Prime(compact)
compact:SetSize(250, 56)
compact:SetPoint("CENTER", UIParent, "CENTER", 0, -180)
compact:SetMovable(true)
compact:EnableMouse(true)
compact:SetClampedToScreen(true)
compact:Hide()

local compactBackground = compact:CreateTexture(nil, "BACKGROUND")
compactBackground:SetAllPoints()
local compactEdges = {}
for _, sides in ipairs({ { "TOPLEFT", "TOPRIGHT" }, { "BOTTOMLEFT", "BOTTOMRIGHT" },
    { "TOPLEFT", "BOTTOMLEFT" }, { "TOPRIGHT", "BOTTOMRIGHT" } }) do
    local edge = compact:CreateTexture(nil, "BORDER")
    edge:SetPoint(sides[1])
    edge:SetPoint(sides[2])
    if #compactEdges < 2 then edge:SetHeight(1) else edge:SetWidth(1) end
    compactEdges[#compactEdges + 1] = edge
end
local titleViewport = CreateFrame("ScrollFrame", nil, compact)
titleViewport:SetPoint("TOPLEFT", 12, -9)
titleViewport:SetSize(162, 17)
titleViewport:EnableMouse(true)
local titleChild = CreateFrame("Frame", nil, titleViewport)
titleChild:SetSize(162, 17)
titleChild:EnableMouse(false)
titleViewport:SetScrollChild(titleChild)

local title = titleChild:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
local fontPath = title:GetFont()
title:SetFont(fontPath, 11, "")
title:SetPoint("LEFT", titleChild, "LEFT", 0, 0)
title:SetWordWrap(false)

local compactTime = font(compact, "GameFontNormalSmall", 12, -33, 110)
local timeFont = compactTime:GetFont()
compactTime:SetFont(timeFont, 11, "")
compactTime:SetText("Stopped")
compactTime:SetWordWrap(false)
style.Font(title, 12, "medium")
style.Font(compactTime, 11)

local compactMoving = false

local function finishCompactMove()
    if not compactMoving then
        return
    end
    compactMoving = false
    savePosition(compact, "compactPosition")
end

-- Compact Title

local titleRepeat = titleChild:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
titleRepeat:SetFont(fontPath, 11, "")
titleRepeat:SetWordWrap(false)
style.Font(titleRepeat, 12)
titleRepeat:Hide()

local marqueeText, marqueeLimit, marqueePosition = nil, 0, 0
local marqueeDirection, marqueeWait, marqueeTick = 1, 2, 0
local marqueeCycle = 0

local function scrollMode()
    return db and db.compactScrollMode or "loop"
end

local function loopingTitle()
    return scrollMode() == "loop"
end

local function hideTitleTooltip()
    if GameTooltip:GetOwner() == titleViewport then
        GameTooltip:Hide()
    end
end

local function showTitleTooltip()
    if compactMoving or (db and db.compactTitleTooltip == false) then
        return
    end
    local index = current or selected
    if not tracks[index] then
        return
    end
    GameTooltip:SetOwner(titleViewport, "ANCHOR_TOP")
    GameTooltip:SetText(safe(label(tracks[index])), 1, 1, 1, 1, true)
    GameTooltip:Show()
end

titleViewport:SetScript("OnEnter", showTitleTooltip)
titleViewport:SetScript("OnLeave", hideTitleTooltip)
titleViewport:SetScript("OnHide", hideTitleTooltip)

local function resetMarquee()
    local width = math.ceil(title:GetStringWidth())
    local viewportWidth = titleViewport:GetWidth()
    marqueeLimit = math.max(0, width - viewportWidth)
    marqueePosition = 0
    marqueeDirection = 1
    marqueeWait = 2
    marqueeTick = 0
    title:SetWidth(math.max(width, 1))
    style.SetText(titleRepeat, marqueeText or "")
    titleRepeat:SetWidth(math.max(width, 1))
    marqueeCycle = width + 40
    titleRepeat:ClearAllPoints()
    titleRepeat:SetPoint("LEFT", titleChild, "LEFT", marqueeCycle, 0)
    local looping = loopingTitle() and marqueeLimit > 0
    titleRepeat:SetShown(looping)
    titleChild:SetWidth(looping and (marqueeCycle + width) or math.max(viewportWidth, width))
    titleViewport:UpdateScrollChildRect()
    titleViewport:SetHorizontalScroll(0)
end

local function setTitle(value)
    if value == marqueeText then
        return
    end
    marqueeText = value
    title:SetWidth(0)
    style.SetText(title, value)
    resetMarquee()
    if GameTooltip:GetOwner() == titleViewport and GameTooltip:IsShown() then
        showTitleTooltip()
    end
end

compact:SetScript("OnUpdate", function(self, elapsed)
    if compactMoving and not IsMouseButtonDown("LeftButton") then
        finishCompactMove()
    end
    if marqueeLimit <= 0 or scrollMode() == "static" then
        return
    end
    local looping = loopingTitle()
    if not looping and marqueeWait > 0 then
        marqueeWait = math.max(0, marqueeWait - elapsed)
        return
    end
    marqueeTick = marqueeTick + elapsed
    if marqueeTick < 1 / 30 then
        return
    end
    local delta = math.min(marqueeTick, 0.1)
    marqueeTick = 0
    if looping then
        marqueePosition = (marqueePosition + 24 * delta) % marqueeCycle
    else
        marqueePosition = marqueePosition + marqueeDirection * 24 * delta
        if marqueePosition >= marqueeLimit then
            marqueePosition = marqueeLimit
            marqueeDirection = -1
            marqueeWait = 2
        elseif marqueePosition <= 0 then
            marqueePosition = 0
            marqueeDirection = 1
            marqueeWait = 2
        end
    end
    titleViewport:SetHorizontalScroll(marqueePosition)
end)

-- Compact Appearance

local function applyOpacity()
    local hovered = false
    for _, control in ipairs(compactButtons) do
        if control.hovered then
            hovered = true
        end
        control:SetAlpha(control.hovered and 1 or opacity(db and db.compactButtonOpacity, 0.2, 0.75))
    end
    local textAlpha = hovered and 1 or opacity(db and db.compactTextOpacity, 0.2, 0.85)
    title:SetAlpha(textAlpha)
    titleRepeat:SetAlpha(textAlpha)
    compactTime:SetAlpha(textAlpha)
    local alpha = opacity(db and db.compactBackground, 0, 0.85)
    local background, border = style.Color("background"), style.Color("border")
    compactBackground:SetColorTexture(background[1], background[2], background[3], alpha)
    for _, edge in ipairs(compactEdges) do
        edge:SetColorTexture(border[1], border[2], border[3], math.min(1, alpha * 2) * 0.85)
        edge:Show()
    end
end

-- Compact Buttons and Wheel Volume

local function showCompactButtonTooltip(control, caption)
    GameTooltip:SetOwner(control, "ANCHOR_TOP")
    GameTooltip:SetText(caption)
    GameTooltip:AddLine("Music volume: " .. percentText(musicVolume() * 100) .. "%", 1, 1, 1)
    GameTooltip:AddLine("Mousewheel: volume +/-1%", 0.75, 0.85, 1)
    GameTooltip:Show()
end

local function hoverHandlers(control, caption)
    control.tooltipCaption = caption
    control:HookScript("OnEnter", function(self)
        self.hovered = true
        applyOpacity()
        if caption then
            showCompactButtonTooltip(self, caption)
        end
    end)
    control:HookScript("OnLeave", function(self)
        self.hovered = false
        applyOpacity()
        GameTooltip:Hide()
    end)
    control:HookScript("OnHide", function(self)
        self.hovered = false
        applyOpacity()
        GameTooltip:Hide()
    end)
    control:EnableMouseWheel(true)
    control:HookScript("OnMouseWheel", function(self, delta)
        if delta == 0 then
            return
        end
        local value = musicVolume() * 100
        if delta > 0 then
            value = math.floor(value + 0.00001) + delta
        else
            value = math.ceil(value - 0.00001) + delta
        end
        setMusicVolumePercent(value)
        if self.hovered and caption then
            showCompactButtonTooltip(self, caption)
        end
    end)
    compactButtons[#compactButtons + 1] = control
end

-- Playback Display

local function updateCompactStatus()
    if GetCVar("Sound_EnableMusic") == "0" then
        compactTime:SetText("Music is off")
        compactTime:SetTextColor(1, 0.35, 0.35)
        return
    end
    compactTime:SetTextColor(0.56, 0.53, 0.62)
    if not playing or not current or not tracks[current] then
        compactTime:SetText(playbackStatus or "Stopped")
        return
    end
    local lilac = style.Color("secondary")
    local elapsed = string.format("|cff%02x%02x%02x%s|r", math.floor(lilac[1] * 255 + 0.5),
        math.floor(lilac[2] * 255 + 0.5), math.floor(lilac[3] * 255 + 0.5), clock(math.max(0, GetTime() - started)))
    if db and db.compactElapsedOnly then
        compactTime:SetText(elapsed)
        return
    end
    local duration = gameMonitor.duration(tracks[current])
    compactTime:SetText(elapsed .. " / " .. (duration > 0 and clock(duration) or "--:--"))
end

local function updateTime()
    if not current then
        return
    end
    updateCompactStatus()
    if maliUpdate then
        maliUpdate()
    end
end

refresh = function()
    FauxScrollFrame_Update(scroll, #filtered, visibleRows, ROW_HEIGHT)
    local offset = FauxScrollFrame_GetOffset(scroll)
    local playingPlace = playing and current and tracks[current] and tracks[current].place
    local accent, secondary = style.Color("accent"), style.Color("secondary")
    for index = 1, math.max(visibleRows, #rows) do
        local row = index <= visibleRows and getRow(index) or rows[index]
        local entry = index <= visibleRows and filtered[offset + index] or nil
        row.track = entry
        row.chevron:Hide()
        row.speaker:Hide()
        row.edge:Hide()
        row.title:ClearAllPoints()
        row.title:SetPoint("RIGHT", -70, 0)
        if type(entry) == "table" then
            -- Mark only the header that holds the playing track, and only while it is
            -- closed; once it is open the track row itself carries the marker.
            local holds
            if entry.place then
                holds = playingPlace == entry.place
            else
                holds = playingPlace and playingPlace.category == entry.category
            end
            local marker = holds and not entry.open and PLAYING_MARK or ""
            local indent = entry.place and 24 or 6
            row.header:Hide()
            style.SetIcon(row.chevron, entry.open and "chevron-down" or "chevron-right")
            row.chevron:ClearAllPoints()
            row.chevron:SetPoint("LEFT", indent, 0)
            local chevron = entry.open and secondary or { 0.56, 0.53, 0.62 }
            row.chevron:SetVertexColor(chevron[1], chevron[2], chevron[3])
            row.chevron:Show()
            row.title:SetPoint("LEFT", indent + 18, 0)
            local name = safe(entry.place and entry.place.name or entry.category.name)
            if entry.open then
                name = string.format("|cff%02x%02x%02x%s|r", math.floor(secondary[1] * 255 + 0.5),
                    math.floor(secondary[2] * 255 + 0.5), math.floor(secondary[3] * 255 + 0.5), name)
            end
            style.SetText(row.title, name .. marker)
            if entry.place then
                row.duration:SetText(entry.place.last - entry.place.first + 1 .. "")
            else
                row.duration:SetText(#entry.category.places .. (#entry.category.places == 1 and " place" or " places"))
            end
            row.duration:SetTextColor(0.56, 0.53, 0.62)
            row:Show()
        elseif entry then
            local track = tracks[entry]
            local isCurrent = playing and current == entry
            local indent = track.place and 48 or 12
            if isCurrent then
                local selection = style.Color("selection")
                row.header:SetColorTexture(selection[1], selection[2], selection[3], 0.55)
                row.header:Show()
                row.edge:SetColorTexture(accent[1], accent[2], accent[3], 1)
                row.edge:Show()
            else
                row.header:Hide()
            end
            if isCurrent then
                row.speaker:ClearAllPoints()
                row.speaker:SetPoint("LEFT", indent, 0)
                row.speaker:SetVertexColor(accent[1], accent[2], accent[3])
                row.speaker:Show()
                row.title:SetPoint("LEFT", indent + 18, 0)
                style.SetText(row.title, "|cffffffff" .. safe(label(track)) .. "|r")
            else
                row.title:SetPoint("LEFT", indent, 0)
                style.SetText(row.title, safe(label(track)))
            end
            row.duration:SetText(gameMonitor.duration(track) > 0 and clock(gameMonitor.duration(track)) or "--:--")
            if isCurrent then
                row.duration:SetTextColor(secondary[1], secondary[2], secondary[3])
            else
                row.duration:SetTextColor(0.56, 0.53, 0.62)
            end
            row:Show()
        else
            row.header:Hide()
            row:Hide()
        end
    end
    local index = current or selected
    setTitle(tracks[index] and safe(label(tracks[index])) or "MaliMusicPlayer")
    updateCompactStatus()
    if maliUpdate then
        maliUpdate()
    end
end

-- Your music lives in the companion add-on MaliMusic, made by the library updater.
function library.companionState()
    if MaliMusicPlayerLibrary then
        return "loaded"
    end
    local getInfo = (C_AddOns and C_AddOns.GetAddOnInfo) or GetAddOnInfo
    if not getInfo then
        return "unknown"
    end
    local ok, name, _, _, loadable, reason = pcall(getInfo, "MaliMusic")
    if not ok or not name or reason == "MISSING" then
        return "missing"
    end
    if reason == "INTERFACE_VERSION" then
        return "outdated"
    end
    return loadable and "loaded" or "disabled"
end

function library.musicHelp()
    local state = library.companionState()
    if state == "disabled" then
        return "Your music add-on \"MaliMusic\" is turned off.\n\n"
            .. "Enable it in the AddOns list at character select, then restart WoW."
    elseif state == "outdated" then
        return "Your music add-on \"MaliMusic\" is out of date.\n\n"
            .. "Run the library updater again (it refreshes it), then restart WoW."
    elseif state == "loaded" then
        return "No MP3s in your library yet.\n\n"
            .. "Put music in Interface/AddOns/MaliMusic/mp3, run the library updater, then restart WoW."
    end
    return "No music library yet.\n\nPut your MP3s in Interface/AddOns/MaliMusic/mp3 (create the folders if needed), "
        .. "then run the library updater in the MaliMusicPlayer folder (UpdateLibrary.cmd on Windows, "
        .. "UpdateLibrary.command on Mac, UpdateLibrary.sh on Linux) and restart WoW."
end

local function find(text, query)
    return string.find(string.lower(text or ""), query, 1, true) ~= nil
end

-- On the Game Music tab, filtered mixes header entries (tables) with track indexes
-- (numbers) so one scrolling list shows Category > Place > Tracks.
rebuild = function(keepOffset)
    local offset = keepOffset and FauxScrollFrame_GetOffset(scroll) or 0
    wipe(filtered)
    if library.gameNote then
        library.gameNote:Hide()
        library.musicNote:Hide()
    end
    local query = string.lower(search:GetText() or "")
    local total, matches = 0, 0
    if browseGame then
        local expanded = db and db.gameExpanded or {}
        local searching = query ~= ""
        for _, category in ipairs(gameCategories) do
            local categoryHit = searching and find(category.name, query)
            local categoryOpen = searching or expanded[category.key]
            local placeRows = {}
            for _, place in ipairs(category.places) do
                local placeHit = categoryHit or (searching and find(place.name, query))
                local hits = {}
                for index = place.first, place.last do
                    if not searching or placeHit or find(label(tracks[index]), query) then
                        hits[#hits + 1] = index
                    end
                end
                total = total + (place.last - place.first + 1)
                matches = matches + #hits
                if #hits > 0 then
                    local open = searching or expanded[place.key]
                    placeRows[#placeRows + 1] = { key = place.key, place = place, category = category, open = open }
                    if open then
                        for _, index in ipairs(hits) do
                            placeRows[#placeRows + 1] = index
                        end
                    end
                end
            end
            if #placeRows > 0 then
                filtered[#filtered + 1] = { key = category.key, category = category, open = categoryOpen }
                if categoryOpen then
                    for _, entry in ipairs(placeRows) do
                        filtered[#filtered + 1] = entry
                    end
                end
            end
        end
    else
        total = mp3Count
        if mp3Count == 0 and library.musicNote then
            library.musicNote:SetText(library.musicHelp())
            library.musicNote:Show()
        end
        for index = 1, mp3Count do
            if query == "" or find(label(tracks[index]), query) then
                filtered[#filtered + 1] = index
            end
        end
        matches = #filtered
    end
    listLabel:SetText(browseGame and "Game music" or "Your library")
    if browseGame and total == 0 then
        resultCount:SetText("Forever only")
        library.gameNote:Show()
    elseif query == "" then
        resultCount:SetText(total .. (total == 1 and " track" or " tracks"))
    else
        resultCount:SetText(matches .. " of " .. total)
    end
    offset = math.max(0, math.min(offset, #filtered - visibleRows))
    FauxScrollFrame_SetOffset(scroll, offset)
    if scroll.ScrollBar then
        scroll.ScrollBar:SetValue(offset * ROW_HEIGHT)
    end
    refresh()
end

scroll:SetScript("OnVerticalScroll", function(self, offset)
    FauxScrollFrame_OnVerticalScroll(self, offset, ROW_HEIGHT, refresh)
end)
library.lastQuery = ""
search:SetScript("OnTextChanged", function(self)
    local query = self:GetText() or ""
    if query ~= library.lastQuery then
        library.lastQuery = query
        rebuild()
    end
end)

-- Playback Controls

local function stop()
    playing = false
    retryTrack, retryPosition, playbackStatus = nil, nil, nil
    stopHandle()
    StopMusic()
    refresh()
end

local function audioBlock()
    if GetCVar("Sound_EnableAllSound") == "0" then
        return "Sound disabled"
    elseif GetCVar("Sound_EnableMusic") == "0" then
        return "Music disabled"
    elseif musicVolume() <= 0 then
        return "Muted externally"
    end
end

-- The player plays through WoW's music channel, so sound, music and music volume must all be on.
local failureNotice = { last = nil, time = 0 }
failureNotice.help = {
    ["Music disabled"] = "Music is off. The player plays through WoW's music channel, so turn music on to listen.",
    ["Sound disabled"] = "Game sound is off. Turn sound on to listen.",
    ["Muted externally"] = "Music volume is at 0%. Raise it to listen.",
    ["Playback failed"] = "That track would not play. The file may have been moved or renamed; press Play to retry.",
}
local function playbackFailure(index, position, status)
    stop()
    retryTrack, retryPosition, playbackStatus = index, position, status
    local help = failureNotice.help[status] or status
    refresh()
    trace(status .. " track=" .. tostring(index))
    if status ~= failureNotice.last or GetTime() - failureNotice.time > 30 then
        say(help)
    end
    failureNotice.last, failureNotice.time = status, GetTime()
    return false
end

play = function(index, position, explicitNavigation)
    local track = tracks[index]
    if not track then
        say("No track selected or available.")
        return false
    end
    if not explicitNavigation and retryTrack == index then
        position = retryPosition
    end
    local blocked = audioBlock()
    if blocked then
        return playbackFailure(index, position, blocked)
    end
    stopHandle()
    playing = false
    PlayMusic("Interface/AddOns/MaliMusicPlayer/Silence.ogg")
    local success, handle = PlaySoundFile(track.fileDataID or track.path, "Music")
    local source = sourceOf(index)
    trace("Play: source=" .. source .. " track=" .. index .. " fileDataID=" .. tostring(track.fileDataID)
        .. " success=" .. tostring(success) .. " handle=" .. tostring(handle))
    if not success or not handle then
        if handle then
            StopSound(handle)
        end
        return playbackFailure(index, position, "Playback failed")
    end
    local history = histories[source]
    if position then
        history.position = position
    elseif history[history.position] ~= index then
        local discarded = #history - history.position
        for slot = #history, history.position + 1, -1 do
            history[slot] = nil
        end
        history[#history + 1] = index
        local trimmed = #history > 11
        if trimmed then
            table.remove(history, 1)
        end
        history.position = #history
        trace("History: source=" .. source .. " discardedForward=" .. discarded
            .. " trimmedOldest=" .. (trimmed and 1 or 0))
    end
    current = index
    rememberSelection(index)
    retryTrack, retryPosition, playbackStatus = nil, nil, nil
    soundHandle = handle
    gameMonitor.seen, gameMonitor.interrupted = false, loading
    started = GetTime()
    playing = true
    updateTime()
    sync()
    refresh()
    return true
end

advance = function(direction, automatic)
    local outgoing = current or selected
    if not tracks[outgoing] then
        return false
    end
    local source = sourceOf(outgoing)
    local history = histories[source]
    -- MP3s move through your whole library; game tracks stay inside their place
    -- (Capitals > Darnassus, say), so Next, Shuffle and Repeat work like a small playlist.
    local first, count = 1, mp3Count
    local place = tracks[outgoing].place
    if place then
        first, count = place.first, place.last - place.first + 1
    end
    if count < 1 then
        return false
    end
    local shuffle = db and db.shuffle
    local repeatTrack = db and db.repeatTrack
    local index, position, reason = outgoing, nil, "sequential"
    if automatic and repeatTrack then
        reason = "repeat"
    elseif direction < 0 and history.position > 1 and tracks[history[history.position - 1]]
        and tracks[history[history.position - 1]].place == place then
        position = history.position - 1
        index, reason = history[position], "history-back"
    elseif direction > 0 and history.position < #history and not (automatic and shuffle)
        and tracks[history[history.position + 1]] and tracks[history[history.position + 1]].place == place then
        position = history.position + 1
        index, reason = history[position], "history-forward"
    elseif direction < 0 and shuffle then
        return false
    elseif shuffle and count > 1 then
        index = first + math.random(count - 1) - 1
        if index >= outgoing then
            index = index + 1
        end
        reason = "shuffle"
    else
        index = first + ((outgoing - first + direction) % count)
    end
    trace("Advance: " .. (automatic and "automatic" or "manual") .. " source=" .. source
        .. " from=" .. outgoing .. " to=" .. index .. " reason=" .. reason
        .. " repeat=" .. tostring(repeatTrack) .. " shuffle=" .. tostring(shuffle))
    return play(index, position, true)
end

local function togglePlaybackSetting(key, source)
    if db then
        db[key] = not db[key]
        trace("Setting: " .. key .. "=" .. tostring(db[key]) .. " via " .. source)
        sync()
    end
end

local function playSelected()
    play(retryTrack or current or selected)
end

sync = function()
    local game = current and sourceOf(current) == "game"
    local shuffleText = db and db.shuffle and "Shuffle: On" or "Shuffle: Off"
    local repeatText = db and db.repeatTrack and "Repeat: On" or "Repeat: Off"
    -- Game tracks can only move on by themselves if the client can tell when a sound
    -- ends (C_Sound.IsPlaying). Without it they play once, so Shuffle / Repeat do nothing.
    game = game and not gameMonitor.status
    if game then
        shuffleText, repeatText = "Shuffle: N/A", "Repeat: N/A"
    end
    local function apply(shuffleControl, repeatControl)
        shuffleControl:SetText(shuffleText)
        repeatControl:SetText(repeatText)
        if game then
            shuffleControl:Disable()
            repeatControl:Disable()
        else
            shuffleControl:Enable()
            repeatControl:Enable()
        end
    end
    if menuShuffle and menuRepeat then
        apply(menuShuffle, menuRepeat)
    end
end

-- Volume

syncVolume = function()
    if maliSyncVolume then
        maliSyncVolume()
    end
end

-- Music Setting

local function syncMusicToggle()
    updateCompactStatus()
    if maliUpdate then
        maliUpdate()
    end
end

f:SetScript("OnShow", function()
    sync()
    syncVolume()
    syncMusicToggle()
end)
style.Prime(f)

-- Player Modes

setCompact = function(enabled)
    compact.mmpPreview = nil
    if db then
        db.compactMode = enabled
    end
    if enabled then
        f:Hide()
        applyOpacity()
        updateCompactStatus()
        compact:Show()
    else
        compact:Hide()
        f:Show()
    end
end

f:HookScript("OnHide", function()
    compact.mmpPreview = nil
    if db and db.compactOnClose then
        db.compactMode = true
        applyOpacity()
        updateCompactStatus()
        compact:Show()
    else
        compact:Hide()
    end
end)

-- While Settings or Flavor is open, show the compact player as a live preview.
f.onTabShown = function(which)
    local previewing = (which == "settings" or which == "flavor") and f:IsShown()
    if previewing and not compact:IsShown() then
        compact.mmpPreview = true
        applyOpacity()
        updateCompactStatus()
        compact:Show()
    elseif not previewing and compact.mmpPreview then
        compact.mmpPreview = nil
        compact:Hide()
    end
end
f:HookScript("OnShow", function()
    if currentTab then
        f.onTabShown(currentTab)
    end
end)

togglePlayer = function()
    if f:IsShown() then
        f:Hide()
    elseif compact:IsShown() then
        compact:Hide()
    elseif db and db.compactMode then
        setCompact(true)
    else
        showTab("library")
        setCompact(false)
    end
end

-- Compact Dimensions

local function compactWidth(value)
    return math.max(180, math.min(360, math.floor((tonumber(value) or 250) + 0.5)))
end

local function applyCompactWidth(value)
    local width = compactWidth(value)
    compact:SetWidth(width)
    titleViewport:SetWidth(width - 48)
    compactTime:SetWidth(width - 120)
    resetMarquee()
end

-- Settings: labels on the left, controls against the right edge.

local sectionRules = {}

local function section(parent, caption, y)
    local heading = style.Font(parent:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall"), 10, "medium")
    heading:SetPoint("TOPLEFT", 22, y)
    heading:SetText(caption:upper())
    heading:SetTextColor(0.56, 0.53, 0.62)
    local rule = parent:CreateTexture(nil, "ARTWORK")
    rule:SetPoint("TOPLEFT", 22 + #caption * 8 + 12, y - 6)
    rule:SetPoint("TOPRIGHT", 0, y - 6)
    rule:SetHeight(1)
    rule.heading = heading
    sectionRules[#sectionRules + 1] = rule
end

-- The rule starts after its heading, which can only be measured once fonts are in.
local function fitRules(parent)
    for _, rule in ipairs(sectionRules) do
        local width = rule.heading:GetParent() == parent and rule.heading:GetStringWidth() or 0
        if width and width > 0 then
            local point, relative, relativePoint, _, y = rule:GetPoint(1)
            rule:SetPoint(point, relative, relativePoint, 22 + math.ceil(width) + 12, y)
        end
    end
end

local function rowLabel(parent, caption, y)
    local label = style.Font(font(parent, "GameFontHighlightSmall", 22, y - 10, 320), 12)
    label:SetText(caption)
    label:SetTextColor(0.85, 0.83, 0.89)
    return label
end

local function flatSlider(slider)
    for _, key in ipairs({ "Low", "High", "Text" }) do
        if type(slider[key]) == "table" then
            slider[key]:SetText("")
        end
    end
    return style.Slider(slider)
end

local function slider(parent, y, minimum, onChange)
    local control = CreateFrame("Slider", nil, parent, "OptionsSliderTemplate")
    control:SetPoint("TOPRIGHT", -56, y - 9)
    control:SetSize(230, 16)
    control:SetMinMaxValues(minimum, 100)
    control:SetValueStep(1)
    if control.SetObeyStepOnDrag then
        control:SetObeyStepOnDrag(true)
    end
    control.value = style.Font(parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"), 11)
    control.value:SetPoint("TOPRIGHT", 0, y - 11)
    control.value:SetWidth(44)
    control.value:SetJustifyH("RIGHT")
    control.value:SetTextColor(0.56, 0.53, 0.62)
    control:SetScript("OnValueChanged", onChange)
    return flatSlider(control)
end

local function checkbox(y, caption, onClick)
    rowLabel(settings, caption, y)
    local check = CreateFrame("CheckButton", nil, settings, "UICheckButtonTemplate")
    check:SetPoint("TOPRIGHT", 3, y - 5)
    check:SetSize(24, 24)
    check:SetScript("OnClick", onClick)
    return style.Check(check)
end

local opacityInitializing = false

local function opacityControl(y, caption, key, minimum)
    rowLabel(settings, caption, y)
    return slider(settings, y, minimum, function(self, value)
        value = math.floor(value + 0.5)
        self.value:SetText(value .. "%")
        if db and not opacityInitializing then
            db[key] = value / 100
        end
        applyOpacity()
    end)
end

section(settings, "Compact player", -150)
local backgroundSlider = opacityControl(-168, "Background opacity", "compactBackground", 0)
local textSlider = opacityControl(-202, "Text opacity", "compactTextOpacity", 20)
local buttonSlider = opacityControl(-236, "Button opacity", "compactButtonOpacity", 20)

rowLabel(settings, "Title scrolling", -270)
local scrollModes = {}

local function syncScrollMode()
    local mode = scrollMode()
    for _, choice in ipairs(scrollModes) do
        style.SetButtonActive(choice, choice.mode == mode)
    end
end

for index, choice in ipairs({ { "static", "Stationary", 84 }, { "bounce", "Back and forth", 104 }, { "loop", "Loop", 60 } }) do
    local control = button(settings, choice[2], 0, -275, choice[3], function()
        if db then
            db.compactScrollMode = choice[1]
            syncScrollMode()
            resetMarquee()
        end
    end)
    control:ClearAllPoints()
    if index == 1 then
        control:SetPoint("TOPRIGHT", 0, -275)
    else
        control:SetPoint("TOPRIGHT", scrollModes[index - 1], "TOPLEFT", 1, 0)
    end
    control.mode = choice[1]
    scrollModes[index] = control
end

local titleTooltipCheck = checkbox(-304, "Show title tooltip", function(self)
    if not db then
        return
    end
    db.compactTitleTooltip = self:GetChecked() and true or false
    if not db.compactTitleTooltip then
        hideTitleTooltip()
    end
end)
local elapsedOnlyCheck = checkbox(-338, "Show elapsed time only", function(self)
    if not db then
        return
    end
    db.compactElapsedOnly = self:GetChecked() and true or false
    updateCompactStatus()
end)
rowLabel(settings, "Position", -372)
local resetButton = button(settings, "Reset", 0, -377, 80, function()
    finishCompactMove()
    hideTitleTooltip()
    compact:ClearAllPoints()
    compact:SetPoint("CENTER", UIParent, "CENTER", 0, -180)
    if db then
        db.compactPosition = nil
    end
end)
resetButton:ClearAllPoints()
resetButton:SetPoint("TOPRIGHT", 0, -377)

section(settings, "Full player", -418)
rowLabel(settings, "Opacity", -436)
local fullOpacitySlider = slider(settings, -436, 33, function(self, value)
    local alpha = opacity(math.floor(value + 0.5) / 100, 0.33, 1)
    self.value:SetText(math.floor(alpha * 100 + 0.5) .. "%")
    if db and not opacityInitializing then
        db.fullPlayerOpacity = alpha
    end
    f:SetAlpha(alpha)
end)
local compactOnCloseCheck = checkbox(-470, "Switch to compact when closing", function(self)
    if db then
        db.compactOnClose = self:GetChecked() and true or false
    end
end)

section(settings, "Sound", -516)
local syncBackgroundAudio
local backgroundAudioCheck = checkbox(-534, "Allow music in background", function(self)
    SetCVar("Sound_EnableSoundWhenGameIsInBG", self:GetChecked() and "1" or "0")
    syncBackgroundAudio()
end)
local backgroundAudioNote = font(settings, "GameFontDisableSmall", 22, -566, 500)
backgroundAudioNote:SetWordWrap(true)
backgroundAudioNote:SetText(
    "Recommended, so your MP3s keep playing when you switch away from WoW. "
        .. "It changes WoW's Sound in Background setting for all game audio."
)

syncBackgroundAudio = function()
    backgroundAudioCheck:SetChecked(GetCVar("Sound_EnableSoundWhenGameIsInBG") == "1")
end
settings:HookScript("OnShow", function(self)
    syncBackgroundAudio()
    fitRules(self)
end)

showTab("library")

-- Help

font(help, "GameFontNormalLarge", 24, -150, 550):SetText("Adding your music")

local helpSteps = font(help, "GameFontHighlight", 24, -184, 550)
local helpFont = helpSteps:GetFont()
helpSteps:SetFont(helpFont, 14, "")
helpSteps:SetSpacing(5)
helpSteps:SetWordWrap(true)
helpSteps:SetText(
    "|cffffd1001. Add your MP3 files|r\n"
        .. "Put your music in (create the folders if needed):\n"
        .. "|cff70cfffInterface/AddOns/MaliMusic/mp3/|r\n"
        .. "Add-on updates never touch this folder.\n\n"
        .. "|cffffd1002. Update your library|r\n"
        .. "In |cff70cfffInterface/AddOns/MaliMusicPlayer/|r run |cff70cfffUpdateLibrary.cmd|r (Windows),\n"
        .. "|cff70cfffUpdateLibrary.command|r (Mac) or |cff70cfffUpdateLibrary.sh|r (Linux).\n\n"
        .. "|cffffd1003. Restart WoW|r\n"
        .. "Keep |cff70cfffMaliMusic|r enabled in the AddOns list."
)

local helpNote = font(help, "GameFontHighlight", 24, -184, 550)
helpNote:ClearAllPoints()
helpNote:SetPoint("TOPLEFT", helpSteps, "BOTTOMLEFT", 0, -24)
helpNote:SetFont(helpFont, 13, "")
helpNote:SetSpacing(4)
helpNote:SetWordWrap(true)
helpNote:SetText(
    "WoW cannot scan your music folder directly. Whenever you add, remove, or rename music, "
        .. "run the library updater again, then type |cff70cfff/reload|r."
)

local helpPause = font(help, "GameFontHighlight", 24, -184, 550)
helpPause:ClearAllPoints()
helpPause:SetPoint("TOPLEFT", helpNote, "BOTTOMLEFT", 0, -24)
helpPause:SetFont(helpFont, 13, "")
helpPause:SetSpacing(4)
helpPause:SetWordWrap(true)
helpPause:SetText(
    "|cffffd100Why no Pause / Resume?|r\n"
        .. "MaliMusicPlayer acts as a replacement soundtrack for WoW, "
        .. "suppressing the normal background music and playing your MP3s "
        .. "through the game's Music audio channel.\n\n"
        .. "WoW's addon audio controls let us start and stop tracks, "
        .. "but not pause them or resume from a saved position. "
        .. "Stop ends playback; Play starts the track again from the beginning. "
        .. "This is a limitation of the controls WoW provides to addons, "
        .. "not a missing player feature."
)

-- Flavor (own scope: keeps the main chunk under the 200-local limit)

do
local sweep = select(2, ...).sweep
local syncFlavor
section(flavor, "Flavor", -150)
local profileDropdown = style.Dropdown(flavor, 380)
profileDropdown:SetPoint("TOPLEFT", 22, -170)

-- Saving swaps the dropdown for a name box in the same spot.
local nameBox = CreateFrame("EditBox", nil, flavor, "InputBoxTemplate")
nameBox:SetPoint("TOPLEFT", 26, -170)
nameBox:SetSize(376, 26)
nameBox:SetAutoFocus(false)
nameBox:SetMaxLetters(32)
style.EditBox(nameBox, "Name this profile")
nameBox:Hide()

local saveButton, cancelSave
local function setSaving(saving)
    profileDropdown:Close()
    profileDropdown:SetShown(not saving)
    nameBox:SetShown(saving)
    cancelSave:SetShown(saving)
    saveButton:SetText(saving and "Save" or "Save as...")
    if saving then
        nameBox:SetText("")
        nameBox:SetFocus()
    else
        nameBox:ClearFocus()
    end
end
local function saveProfile()
    if not nameBox:IsShown() then
        setSaving(true)
        return
    end
    local name = strtrim(nameBox:GetText() or "")
    if name == "" then
        return
    end
    local replacing = style.Profile(name) ~= nil
    style.SaveProfile(name)
    setSaving(false)
    say((replacing and "Updated" or "Saved") .. " color profile \"" .. safe(name) .. "\".")
    syncFlavor()
end
saveButton = button(flavor, "Save as...", 412, -171, 90, saveProfile)
cancelSave = style.IconButton(flavor, "close", 24, 12)
cancelSave:SetPoint("LEFT", saveButton, "RIGHT", 6, 0)
cancelSave:SetScript("OnClick", function() setSaving(false) end)
cancelSave:Hide()
nameBox:SetScript("OnEnterPressed", saveProfile)
nameBox:SetScript("OnEscapePressed", function() setSaving(false) end)

-- One list: built-in presets, then your saved profiles (deletable).
profileDropdown.getItems = function()
    local items = { { header = "Presets" } }
    for _, preset in ipairs(style.presets) do
        items[#items + 1] = { text = preset.name, colors = preset.colors, current = style.ColorsMatch(preset.colors) }
    end
    items[#items + 1] = { header = "Your profiles" }
    local names = style.ProfileNames()
    for _, name in ipairs(names) do
        local colors = style.Profile(name)
        items[#items + 1] = { text = name, profile = name, colors = colors, deletable = true,
            current = style.ColorsMatch(colors) }
    end
    if #names == 0 then
        items[#items + 1] = { text = "None saved yet. Use Save as...", inert = true }
    end
    return items
end
profileDropdown.onSelect = function(item)
    if item.profile then
        style.LoadProfile(item.profile)
    else
        style.UseColors(item.colors)
    end
    syncFlavor()
end
local function deleteProfile(name)
    style.DeleteProfile(name)
    say("Deleted color profile \"" .. safe(name) .. "\".")
    syncFlavor()
end
if StaticPopupDialogs then
    StaticPopupDialogs.MALIMUSICPLAYER_DELETE_PROFILE = {
        text = "Delete color profile \"%s\"?\nThis can't be undone.",
        button1 = DELETE or "Delete",
        button2 = CANCEL or "Cancel",
        OnAccept = function(_, name)
            if name then
                deleteProfile(name)
            end
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        enterClicksFirstButton = true,
        preferredIndex = 3,
    }
end
profileDropdown.onDelete = function(item)
    if not item.profile then
        return
    end
    profileDropdown:Close()
    if StaticPopup_Show and StaticPopupDialogs and StaticPopupDialogs.MALIMUSICPLAYER_DELETE_PROFILE then
        StaticPopup_Show("MALIMUSICPLAYER_DELETE_PROFILE", safe(item.profile), nil, item.profile)
    else
        deleteProfile(item.profile)
    end
end

local preview = sweep.Bar(flavor, 3, 0, 0, function()
    local background = style.Color("background")
    return { background[1] * 2.2, background[2] * 2.1, background[3] * 2.4, 1 }
end)
preview:SetPoint("TOPLEFT", 22, -208)
preview:SetWidth(480)
preview:SetFraction(1)
font(flavor, "GameFontDisableSmall", 22, -218, 480):SetText("The progress bar's sweep comes with the flavor.")

section(flavor, "Colors", -252)
local swatches = {}

for index, entry in ipairs(style.colorNames) do
    local column, line = (index - 1) % 2, math.floor((index - 1) / 2)
    local x, y = 22 + column * 270, -272 - line * 32
    local swatch = style.Swatch(flavor, 18)
    swatch:SetPoint("TOPLEFT", x, y)
    swatch.label = style.Font(font(flavor, "GameFontHighlightSmall", x + 30, y - 3, 230), 12)
    swatch.label:SetTextColor(0.85, 0.83, 0.89)
    swatch.label:SetText(entry.label)
    swatch:SetScript("OnClick", function()
        if not style.PickColor(entry.key, function() syncFlavor() end) then
            say("The color picker is not available on this client.")
        end
    end)
    swatch:HookScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(entry.label)
        GameTooltip:AddLine("Click to choose a color.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    swatch:HookScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    swatch.key = entry.key
    swatches[#swatches + 1] = swatch
end

local colorNote = font(flavor, "GameFontDisableSmall", 22, -374, 480)

button(flavor, "Restore default colors", 22, -400, 180, function()
    style.RestoreColors()
    syncFlavor()
    say("Colors restored to the default, Soulstone.")
end)

-- Name of the preset or profile the current colors match, if any.
local function currentProfileName()
    for _, name in ipairs(style.ProfileNames()) do
        if style.ColorsMatch(style.Profile(name)) then
            return name
        end
    end
    for _, preset in ipairs(style.presets) do
        if style.ColorsMatch(preset.colors) then
            return preset.name
        end
    end
    return "Custom colors"
end

syncFlavor = function()
    profileDropdown:SetValue(currentProfileName(), style.CurrentColors())
    profileDropdown:Refresh()
    for _, swatch in ipairs(swatches) do
        local color = style.Color(swatch.key)
        swatch:SetColor(color[1], color[2], color[3])
    end
    colorNote:SetText("Click a swatch to change one color.")
end
flavor:SetScript("OnShow", function(self)
    syncFlavor()
    fitRules(self)
end)
flavor:HookScript("OnHide", function()
    if nameBox:IsShown() then
        setSaving(false)
    end
end)
end

style.OnApply(function()
    applyOpacity()
    refresh()
end)

-- Mali Style Layout

do
local ui = {}
local sweep = select(2, ...).sweep

local function maliText(parent, size, weight, template)
    return style.Font(parent:CreateFontString(nil, "OVERLAY", template or "GameFontHighlight"), size, weight)
end

-- Shuffle and Repeat: icon buttons. When on, the icon takes the accent color and a
-- short dash sits under it; the names stay in the tooltips.
local function toggleButton(iconName, caption)
    local toggle = style.IconButton(f, iconName, 32, 16)
    toggle.dash = toggle:CreateTexture(nil, "OVERLAY")
    toggle.dash:SetSize(6, 2)
    toggle.dash:SetPoint("BOTTOM", 0, 3)
    local function paint(self)
        local accent = style.Color("accent")
        local lit = self.on and self:IsEnabled()
        self.maliTint = lit and accent or nil
        self.dash:SetColorTexture(accent[1], accent[2], accent[3], 1)
        self.dash:SetShown(lit and true or false)
        style.SetIconActive(self, false)
    end
    toggle:HookScript("OnEnable", paint)
    toggle:HookScript("OnDisable", paint)
    toggle:HookScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(caption .. (self.on and ": on" or ": off"))
        GameTooltip:Show()
    end)
    toggle:HookScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    function toggle:SetOn(on)
        on = on and true or false
        if on ~= self.on then
            self.on = on
            paint(self)
        end
    end
    style.OnApply(function() paint(toggle) end)
    paint(toggle)
    return toggle
end

-- Lines stop short of the window's edges, so they read as spacing rather than boxes.
local function maliLine(parent, y)
    local line = parent:CreateTexture(nil, "ARTWORK")
    line:SetPoint("TOPLEFT", 22, y)
    line:SetPoint("TOPRIGHT", -22, y)
    line:SetHeight(1)
    return line
end

local MALI_HEIGHT = 724
ui.dividers = { maliLine(f, -168) }
-- Under the now playing area and above the transport bar, the lines glow faintly in
-- the flavor's sweep, so the progress bar stays the brightest thing in the window.
for _, spot in ipairs({ { "TOPLEFT", "TOPRIGHT", -126 }, { "BOTTOMLEFT", "BOTTOMRIGHT", 64 } }) do
    local line = sweep.Line(f, 0.4)
    line:SetPoint(spot[1], 22, spot[3])
    line:SetPoint(spot[2], -22, spot[3])
end

-- Header: title (already made with the panel), compact and close icons.
ui.headerClose = style.IconButton(f, "close", 24, 14)
ui.headerClose:SetPoint("TOPRIGHT", -14, -10)
ui.headerClose:SetScript("OnClick", function()
    f:Hide()
end)
ui.headerCompact = style.IconButton(f, "compact", 24, 14)
ui.headerCompact:SetPoint("RIGHT", ui.headerClose, "LEFT", -6, 0)
ui.headerCompact:SetScript("OnClick", function()
    setCompact(true)
end)
for _, control in ipairs({ { ui.headerCompact, "Compact player" }, { ui.headerClose, "Close" } }) do
    control[1]:HookScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(control[2])
        GameTooltip:Show()
    end)
    control[1]:HookScript("OnLeave", function()
        GameTooltip:Hide()
    end)
end

-- Now playing: ui.badge, place path, title, elapsed / progress / total.
ui.badge = CreateFrame("Frame", nil, f)
ui.badge:SetPoint("TOPLEFT", 22, -48)
ui.badge:SetSize(44, 44)
ui.badgeTile = ui.badge:CreateTexture(nil, "BACKGROUND")
ui.badgeTile:SetAllPoints()
ui.badgeIcon = ui.badge:CreateTexture(nil, "ARTWORK")
ui.badgeIcon:SetPoint("CENTER")
ui.badgeIcon:SetSize(22, 22)
style.SetIcon(ui.badgeIcon, "music")

ui.nowPath = maliText(f, 11)
ui.nowPath:SetPoint("TOPLEFT", 78, -50)
ui.nowPath:SetPoint("RIGHT", -22, 0)
ui.nowPath:SetJustifyH("LEFT")
ui.nowPath:SetWordWrap(false)
ui.nowTitle = maliText(f, 16, "medium")
ui.nowTitle:SetPoint("TOPLEFT", 78, -65)
ui.nowTitle:SetPoint("RIGHT", -22, 0)
ui.nowTitle:SetJustifyH("LEFT")
ui.nowTitle:SetWordWrap(false)
ui.nowElapsed = maliText(f, 11)
ui.nowElapsed:SetPoint("TOPLEFT", 22, -100)
ui.nowElapsed:SetWidth(40)
ui.nowElapsed:SetJustifyH("LEFT")
ui.nowTotal = maliText(f, 11)
ui.nowTotal:SetPoint("TOPRIGHT", -22, -100)
ui.nowTotal:SetWidth(44)
ui.nowTotal:SetJustifyH("RIGHT")

local function barTrack()
    local background = style.Color("background")
    return { background[1] * 2.2, background[2] * 2.1, background[3] * 2.4, 1 }
end

ui.nowBar = sweep.Bar(f, 3, 44, 21, barTrack)
ui.nowBar:SetPoint("LEFT", ui.nowElapsed, "RIGHT", 4, 0)
ui.nowBar:SetPoint("RIGHT", ui.nowTotal, "LEFT", -8, 0)

-- Transport bar.
ui.barPrevious = style.IconButton(f, "prev", 32, 16)
ui.barPrevious:SetPoint("BOTTOMLEFT", 22, 16)
ui.barPrevious:SetScript("OnClick", function()
    advance(-1, false)
end)
ui.barPlay = style.IconButton(f, "play", 32, 16)
style.SetIconActive(ui.barPlay, true)
ui.barPlay:SetPoint("LEFT", ui.barPrevious, "RIGHT", 6, 0)
ui.barPlay:SetScript("OnClick", function()
    if playing then
        stop()
    else
        playSelected()
    end
end)
ui.barNext = style.IconButton(f, "next", 32, 16)
ui.barNext:SetPoint("LEFT", ui.barPlay, "RIGHT", 6, 0)
ui.barNext:SetScript("OnClick", function()
    advance(1, false)
end)
ui.barSeparator = f:CreateTexture(nil, "ARTWORK")
ui.barSeparator:SetSize(1, 18)
ui.barSeparator:SetPoint("LEFT", ui.barNext, "RIGHT", 16, 0)
ui.dividers[#ui.dividers + 1] = ui.barSeparator
ui.shuffleToggle = toggleButton("shuffle", "Shuffle")
ui.shuffleToggle:SetPoint("LEFT", ui.barSeparator, "RIGHT", 14, 0)
ui.shuffleToggle:SetScript("OnClick", function()
    togglePlaybackSetting("shuffle", "mali bar")
end)
ui.repeatToggle = toggleButton("repeat", "Repeat")
ui.repeatToggle:SetPoint("LEFT", ui.shuffleToggle, "RIGHT", 4, 0)
ui.repeatToggle:SetScript("OnClick", function()
    togglePlaybackSetting("repeatTrack", "mali bar")
end)

-- Volume: ui.speaker mutes / unmutes music; ui.slim slider sets music volume.
ui.slimText = maliText(f, 11)
ui.slimText:SetPoint("RIGHT", f, "BOTTOMRIGHT", -22, 32)
ui.slimText:SetWidth(36)
ui.slimText:SetJustifyH("RIGHT")
ui.slim = CreateFrame("Slider", nil, f)
ui.slim:SetOrientation("HORIZONTAL")
ui.slim:SetPoint("RIGHT", ui.slimText, "LEFT", -10, 0)
ui.slim:SetSize(120, 16)
ui.slim:SetMinMaxValues(0, 100)
ui.slim:SetValueStep(1)
if ui.slim.SetObeyStepOnDrag then
    ui.slim:SetObeyStepOnDrag(true)
end
ui.slim:EnableMouseWheel(true)
ui.slimTrack = ui.slim:CreateTexture(nil, "BACKGROUND")
ui.slimTrack:SetPoint("LEFT")
ui.slimTrack:SetPoint("RIGHT")
ui.slimTrack:SetHeight(2)
ui.slimThumb = ui.slim:CreateTexture(nil, "OVERLAY")
ui.slimThumb:SetTexture(style.MEDIA .. "knob")
ui.slimThumb:SetSize(10, 10)
ui.slim:SetThumbTexture(ui.slimThumb)
ui.slimFill = ui.slim:CreateTexture(nil, "ARTWORK")
ui.slimFill:SetPoint("LEFT", ui.slimTrack, "LEFT")
ui.slimFill:SetPoint("RIGHT", ui.slimThumb, "CENTER")
ui.slimFill:SetHeight(2)
ui.speaker = style.IconButton(f, "volume", 32, 16)
ui.speaker:SetPoint("RIGHT", ui.slim, "LEFT", -6, 0)
ui.speaker:SetScript("OnClick", function()
    SetCVar("Sound_EnableMusic", GetCVar("Sound_EnableMusic") == "1" and "0" or "1")
    syncMusicToggle()
end)
ui.speaker:HookScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText(GetCVar("Sound_EnableMusic") == "1" and "Turn music off" or "Music is off")
    if GetCVar("Sound_EnableMusic") ~= "1" then
        GameTooltip:AddLine("Click to turn WoW's music on. The player needs it to play anything.", 1, 1, 1, true)
    end
    GameTooltip:Show()
end)
ui.speaker:HookScript("OnLeave", function()
    GameTooltip:Hide()
end)
ui.slimSyncing = false
ui.slim:SetScript("OnValueChanged", function(_, value)
    if not ui.slimSyncing then
        setMusicVolumePercent(value)
    end
end)
ui.slim:SetScript("OnMouseWheel", function(_, delta)
    setMusicVolumePercent(math.floor(musicVolume() * 100 + 0.5) + delta)
end)

maliSyncVolume = function()
    ui.slimSyncing = true
    local actual = musicVolume() * 100
    ui.slim:SetValue(math.max(0, math.min(100, actual)))
    ui.slimText:SetText(actual > 0 and actual < 1 and "<1%" or (math.floor(actual + 0.5) .. "%"))
    ui.slimSyncing = false
end

-- Compact player (Mali): expand icon, previous / play-stop / next, progress line.
-- Its buttons are bare icons: no outline, just white under the mouse.
local function quietButton(iconName, size, iconSize)
    local control = CreateFrame("Button", nil, compact)
    control:SetSize(size, size)
    control.icon = control:CreateTexture(nil, "ARTWORK")
    control.icon:SetPoint("CENTER")
    control.icon:SetSize(iconSize, iconSize)
    function control:SetIcon(name)
        style.SetIcon(self.icon, name)
    end
    control:SetIcon(iconName)
    local function paint(self, lit)
        local color = lit and { 1, 1, 1 } or { 0.74, 0.7, 0.8 }
        self.icon:SetVertexColor(color[1], color[2], color[3])
    end
    control:HookScript("OnEnter", function(self) paint(self, true) end)
    control:HookScript("OnLeave", function(self) paint(self, false) end)
    paint(control, false)
    return control
end

ui.compactExpand = quietButton("expand", 18, 11)
ui.compactExpand:SetPoint("TOPRIGHT", -7, -7)
ui.compactExpand:SetScript("OnClick", function()
    showTab("library")
    setCompact(false)
end)
hoverHandlers(ui.compactExpand, "Open full player")
ui.compactNext = quietButton("next", 22, 13)
ui.compactNext:SetPoint("BOTTOMRIGHT", -10, 8)
ui.compactNext:SetScript("OnClick", function()
    advance(1, false)
end)
hoverHandlers(ui.compactNext)
ui.compactPlay = quietButton("play", 22, 13)
ui.compactPlay:SetPoint("RIGHT", ui.compactNext, "LEFT", -2, 0)
ui.compactPlay:SetScript("OnClick", function()
    if playing then
        stop()
    else
        playSelected()
    end
end)
hoverHandlers(ui.compactPlay)
ui.compactPrevious = quietButton("prev", 22, 13)
ui.compactPrevious:SetPoint("RIGHT", ui.compactPlay, "LEFT", -2, 0)
ui.compactPrevious:SetScript("OnClick", function()
    advance(-1, false)
end)
hoverHandlers(ui.compactPrevious)
ui.compactLine = sweep.Bar(compact, 2, 32, 15, function()
    local background = style.Color("background")
    return { background[1] * 2.2, background[2] * 2.1, background[3] * 2.4, 0.9 }
end)
ui.compactLine:SetPoint("BOTTOMLEFT", 1, 1)
ui.compactLine:SetPoint("BOTTOMRIGHT", -1, 1)

-- Resizing: the main window, which stops at the screen edge, and the compact player width.
select(2, ...).ui.Resizable(f, { 600, 520, 1400, 1400 }, {
    onSave = function(width, height)
        if db then
            db.fullSize = { width, height }
        end
    end,
})

local function makeGrip(parent, size)
    local grip = CreateFrame("Button", nil, parent)
    grip:SetSize(size, size)
    grip:SetPoint("BOTTOMRIGHT", -1, 1)
    grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
    grip:SetFrameLevel(parent:GetFrameLevel() + 20)
    return grip
end

-- Settings, Flavor and Help scroll when the window is shorter than their content.
local function shiftContent(frame, dy, belowY)
    local objects = { frame:GetChildren() }
    for _, region in ipairs({ frame:GetRegions() }) do
        objects[#objects + 1] = region
    end
    for _, object in ipairs(objects) do
        local points, touched = {}, false
        for index = 1, object:GetNumPoints() do
            local point, relative, relativePoint, x, y = object:GetPoint(index)
            if (relative == nil or relative == frame) and (not belowY or y <= belowY) then
                y = y + dy
                touched = true
            end
            points[index] = { point, relative or frame, relativePoint, x, y }
        end
        if touched then
            object:ClearAllPoints()
            for _, saved in ipairs(points) do
                object:SetPoint(saved[1], saved[2], saved[3], saved[4], saved[5])
            end
        end
    end
end

ui.views = {}
local function scrollTab(content, name, height)
    local view = CreateFrame("ScrollFrame", "MaliMusicPlayer" .. name .. "View", f, "UIPanelScrollFrameTemplate")
    view:SetPoint("TOPLEFT", 0, -172)
    view:SetPoint("BOTTOMRIGHT", -22, 70)
    view:Hide()
    content:SetParent(view)
    content:ClearAllPoints()
    content:SetSize(580, height)
    content:Show()
    view:SetScrollChild(content)
    shiftContent(content, 138)
    local bar = view.ScrollBar or _G[view:GetName() .. "ScrollBar"]
    view.scrollBarHideable = true
    view:HookScript("OnScrollRangeChanged", function(self, _, yRange)
        if bar then
            bar:SetShown((yRange or self:GetVerticalScrollRange() or 0) > 1)
        end
    end)
    style.Scroll(view)
    content.view = view
    ui.views[#ui.views + 1] = { view = view, content = content }
end
scrollTab(settings, "Settings", 470)
scrollTab(flavor, "Flavor", 300)
scrollTab(help, "Help", 470)

layout = function()
    scroll:ClearAllPoints()
    scroll:SetPoint("TOPLEFT", 22, -242)
    scroll:SetPoint("BOTTOMRIGHT", -22, 74)
    for _, entry in ipairs(ui.views) do
        entry.view:ClearAllPoints()
        entry.view:SetPoint("TOPLEFT", 0, -172)
        entry.view:SetPoint("BOTTOMRIGHT", -22, 70)
        entry.content:SetWidth(math.max(578, (f:GetWidth() or 610) - 22))
    end
    -- Mid-resize the list can still report its old height, so go by the window's.
    local height = (f:GetHeight() or 0) - 242 - 74
    visibleRows = height > ROW_HEIGHT and math.floor(height / ROW_HEIGHT) or VISIBLE_ROWS
    refresh()
end
f:HookScript("OnSizeChanged", function()
    layout()
end)

compact:SetResizable(true)
if compact.SetResizeBounds then
    compact:SetResizeBounds(180, 56, 400, 56)
elseif compact.SetMinResize then
    compact:SetMinResize(180, 56)
    compact:SetMaxResize(400, 56)
end
ui.compactGrip = makeGrip(compact, 10)
ui.compactGrip:SetAlpha(0.6)
ui.compactGrip:SetScript("OnMouseDown", function(_, which)
    if which == "LeftButton" then
        compact:StartSizing("BOTTOMRIGHT")
    end
end)
ui.compactGrip:SetScript("OnMouseUp", function()
    compact:StopMovingOrSizing()
    compact:SetHeight(56)
    if db then
        db.compactWidth = compactWidth(compact:GetWidth())
    end
    applyCompactWidth(compact:GetWidth())
    savePosition(compact, "compactPosition")
end)
ui.sizingCompact = false
compact:HookScript("OnSizeChanged", function(self, width)
    if ui.sizingCompact then
        return
    end
    ui.sizingCompact = true
    titleViewport:SetWidth(width - 48)
    compactTime:SetWidth(width - 120)
    resetMarquee()
    ui.sizingCompact = false
end)

maliUpdate = function()
    local track = current and tracks[current] or tracks[selected]
    local place = track and track.place
    local path
    if playbackStatus then
        path = "|cffff8080" .. safe(playbackStatus) .. "|r"
    elseif place then
        path = safe(place.category.name .. "  \226\128\186  " .. place.name)
    elseif track then
        path = track.artist and track.artist ~= "" and safe(track.artist) or "Your library"
    else
        path = ""
    end
    if track and not playing then
        path = (current and "Stopped" or "Selected") .. (path ~= "" and "  \194\183  " .. path or "")
    end
    style.SetText(ui.nowPath, path)
    style.SetText(ui.nowTitle, track and safe(track.title or label(track)) or "Pick something to play")
    local duration = playing and track and gameMonitor.duration(track) or 0
    local elapsed = playing and math.max(0, GetTime() - started) or 0
    ui.nowElapsed:SetText(clock(elapsed))
    ui.nowTotal:SetText(duration > 0 and clock(duration) or "--:--")
    local fraction = duration > 0 and math.min(1, elapsed / duration) or 0
    ui.nowBar:SetFraction(fraction)
    ui.compactLine:SetFraction(fraction)
    ui.compactLine:SetShown(playing and duration > 0)
    local icon = playing and "stop" or "play"
    ui.barPlay:SetIcon(icon)
    ui.compactPlay:SetIcon(icon)
    ui.shuffleToggle:SetOn(db and db.shuffle)
    ui.repeatToggle:SetOn(db and db.repeatTrack)
    local gameWithoutEnd = current and sourceOf(current) == "game" and not gameMonitor.status
    ui.shuffleToggle:SetEnabled(not gameWithoutEnd)
    ui.repeatToggle:SetEnabled(not gameWithoutEnd)
    local musicOn = GetCVar("Sound_EnableMusic") == "1" and musicVolume() > 0
    ui.speaker:SetIcon(musicOn and "volume" or "mute")
    style.SetIconDanger(ui.speaker, not musicOn)
end

style.OnApply(function()
    local size = db and type(db.fullSize) == "table" and db.fullSize
    f:SetSize(size and size[1] or 610, size and size[2] or MALI_HEIGHT)
    layout()
    local accent, border, background = style.Color("accent"), style.Color("border"), style.Color("background")
    local secondary = style.Color("secondary")
    for _, line in ipairs(ui.dividers) do
        line:SetColorTexture(border[1], border[2], border[3], 0.45)
    end
    for _, rule in ipairs(sectionRules) do
        rule:SetColorTexture(border[1], border[2], border[3], 0.45)
    end
    ui.badgeTile:SetColorTexture(background[1] * 2, background[2] * 2, background[3] * 2, 1)
    ui.badgeIcon:SetVertexColor(accent[1], accent[2], accent[3])
    ui.nowPath:SetTextColor(0.56, 0.53, 0.62)
    ui.nowTitle:SetTextColor(1, 1, 1)
    ui.nowElapsed:SetTextColor(secondary[1], secondary[2], secondary[3])
    ui.nowTotal:SetTextColor(0.56, 0.53, 0.62)
    ui.slimTrack:SetColorTexture(background[1] * 2.2, background[2] * 2.1, background[3] * 2.4, 1)
    ui.slimFill:SetColorTexture(accent[1], accent[2], accent[3], 1)
    ui.slimThumb:SetVertexColor(0.91, 0.89, 0.94, 1)
    ui.slimText:SetTextColor(0.56, 0.53, 0.62)
    listLabel:SetTextColor(0.56, 0.53, 0.62)
    resultCount:SetTextColor(0.56, 0.53, 0.62)
    resetMarquee()
    if currentTab then
        showTab(currentTab)
    end
    maliSyncVolume()
    maliUpdate()
end)
end

-- Compact Quick Controls

local menu = CreateFrame("Frame", "MaliMusicPlayerQuickControls", compact)
menu:SetSize(244, 256)
menu:SetFrameStrata("DIALOG")
menu:SetClampedToScreen(true)
menu:EnableMouse(true)
menu:Hide()
table.insert(UISpecialFrames, "MaliMusicPlayerQuickControls")
local menuBackground = menu:CreateTexture(nil, "BACKGROUND")
menuBackground:SetAllPoints()
menuBackground:SetColorTexture(0.025, 0.025, 0.035, 0.98)
font(menu, "GameFontNormal", 10, -10, 224):SetText("MaliMusicPlayer - Quick controls")
local menuTrack = font(menu, "GameFontHighlightSmall", 10, -32, 224)
menuTrack:SetWordWrap(false)

local function action(y, caption, callback)
    return button(menu, caption, 8, y, 228, function()
        menu:Hide()
        callback()
    end)
end

action(-55, "Play / restart current track", function()
    playSelected()
end)
action(-82, "Stop", stop)
action(-109, "Previous track", function()
    advance(-1, false)
end)
action(-136, "Next track", function()
    advance(1, false)
end)
menuShuffle = action(-163, "Shuffle: Off", function()
    togglePlaybackSetting("shuffle", "quick menu")
end)
menuRepeat = action(-190, "Repeat: Off", function()
    togglePlaybackSetting("repeatTrack", "quick menu")
end)
action(-217, "Open Settings", function()
    showTab("settings")
    setCompact(false)
end)

local function toggleMenu()
    if menu:IsShown() then
        menu:Hide()
        return
    end
    local index = current or selected
    style.SetText(menuTrack, tracks[index] and safe(label(tracks[index])) or "No track selected")
    sync()
    local x, y = GetCursorPosition()
    local scale = UIParent:GetEffectiveScale()
    menu:ClearAllPoints()
    menu:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", x / scale + 8, y / scale + 8)
    menu:Show()
    GameTooltip:Hide()
end

local away = 0
menu:SetScript("OnShow", function()
    away = 0
end)
menu:SetScript("OnUpdate", function(self, elapsed)
    if self:IsMouseOver() or compact:IsMouseOver() then
        away = 0
    else
        away = away + elapsed
        if away > 0.6 then
            self:Hide()
        end
    end
end)

-- Compact Mouse Input

local titlePressX, titlePressY
local titleDragged = false
local TITLE_DRAG_DISTANCE = 5

local function titleMoved()
    if not titlePressX then
        return false
    end
    local x, y = GetCursorPosition()
    local scale = compact:GetEffectiveScale()
    return ((x - titlePressX) / scale) ^ 2 + ((y - titlePressY) / scale) ^ 2
        >= TITLE_DRAG_DISTANCE ^ 2
end

local function clearTitlePress()
    titlePressX, titlePressY = nil, nil
    titleDragged = false
end

local function compactMouseDown(self, which)
    if which ~= "LeftButton" then
        return
    end
    menu:Hide()
    hideTitleTooltip()
    GameTooltip:Hide()
    if self == titleViewport then
        titlePressX, titlePressY = GetCursorPosition()
        titleDragged = false
    elseif not compactMoving then
        compactMoving = true
        compact:StartMoving()
    end
end

local function compactMouseUp(self, which)
    if which == "LeftButton" then
        local openFull = self == titleViewport and titlePressX
            and not titleDragged and not titleMoved()
        clearTitlePress()
        finishCompactMove()
        if openFull then
            showTab("library")
            setCompact(false)
        end
    elseif which == "RightButton" and not compactMoving then
        clearTitlePress()
        toggleMenu()
    end
end

compact:HookScript("OnUpdate", function()
    if not titlePressX then
        return
    end
    if not IsMouseButtonDown("LeftButton") then
        clearTitlePress()
        finishCompactMove()
    elseif not titleDragged and titleMoved() then
        titleDragged = true
        compactMoving = true
        compact:StartMoving()
    end
end)

for _, surface in ipairs({ compact, titleViewport }) do
    surface:SetScript("OnMouseDown", compactMouseDown)
    surface:SetScript("OnMouseUp", compactMouseUp)
end
compact:HookScript("OnHide", function()
    clearTitlePress()
    finishCompactMove()
    menu:Hide()
    hideTitleTooltip()
    GameTooltip:Hide()
end)

-- Minimap Library Integration

local minimapButton
local minimapBroker
local minimapRetryFrame
local MINIMAP_LAUNCHER = "MaliMusicPlayer"

local function openFromMinimap(which)
    if which == "RightButton" then
        setCompact(true)
    elseif which == "LeftButton" then
        showTab("library")
        setCompact(false)
    end
end

local function createStandardMinimapButton()
    local stub = _G.LibStub
    if not stub then
        return false
    end
    local icon = stub:GetLibrary("LibDBIcon-1.0", true)
    local broker = stub:GetLibrary("LibDataBroker-1.1", true)
    if not icon or not broker or not db then
        return false
    end
    if type(db.minimap) ~= "table" then
        db.minimap = {}
    end
    if tonumber(db.minimap.minimapPos) == nil then
        db.minimap.minimapPos = tonumber(db.minimapAngle) or 225
    end
    if db.minimap.hide == nil then
        db.minimap.hide = false
    end
    local object = broker:GetDataObjectByName(MINIMAP_LAUNCHER)
    if not object then
        object = broker:NewDataObject(MINIMAP_LAUNCHER, {
            type = "launcher",
            text = "MaliMusicPlayer",
            icon = style.MEDIA .. "icon",
            OnClick = function(_, which)
                openFromMinimap(which)
            end,
            OnTooltipShow = function(tooltip)
                tooltip:AddLine("MaliMusicPlayer")
                if current and tracks[current] then
                    tooltip:AddLine((playing and "Playing: " or "Stopped: ") .. safe(label(tracks[current])),
                        1, 1, 1, true)
                end
                tooltip:AddLine("Left-click: open full player", 0.75, 0.85, 1)
                tooltip:AddLine("Right-click: open compact player", 0.75, 0.85, 1)
                tooltip:AddLine("Drag to reposition", 0.75, 0.85, 1)
            end,
        })
    end
    minimapBroker = object
    if not icon:IsRegistered(MINIMAP_LAUNCHER) then
        icon:Register(MINIMAP_LAUNCHER, object, db.minimap)
    else
        icon:Refresh(MINIMAP_LAUNCHER, db.minimap)
    end
    local standard = icon:GetMinimapButton(MINIMAP_LAUNCHER)
    if not standard then
        return false
    end
    local old = minimapButton
    if old and old ~= standard then
        old:SetScript("OnUpdate", nil)
        old:EnableMouse(false)
        old:Hide()
        old:SetParent(nil)
        old:ClearAllPoints()
    end
    minimapButton = standard
    if minimapRetryFrame then
        minimapRetryFrame:UnregisterAllEvents()
    end
    trace(VERSION .. " minimap: LibDBIcon active; launcher registered.")
    return true
end

-- Minimap Fallback

local function createFallbackMinimapButton()
    if minimapButton or not Minimap then
        return
    end
    local control = CreateFrame("Button", "MaliMusicPlayerMinimapButton", Minimap)
    minimapButton = control
    control:SetSize(32, 32)
    control:SetFrameStrata("MEDIUM")
    control:SetFrameLevel(Minimap:GetFrameLevel() + 10)
    control:EnableMouse(true)
    control:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    control:RegisterForDrag("LeftButton")
    local icon = control:CreateTexture(nil, "ARTWORK")
    icon:SetSize(20, 20)
    icon:SetPoint("TOPLEFT", 7, -5)
    icon:SetTexture(style.MEDIA .. "icon")
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local border = control:CreateTexture(nil, "OVERLAY")
    border:SetSize(54, 54)
    border:SetPoint("TOPLEFT")
    border:SetTexture("Interface/Minimap/MiniMap-TrackingBorder")
    control:SetHighlightTexture("Interface/Minimap/UI-Minimap-ZoomButton-Highlight", "ADD")
    local saved = db and type(db.minimap) == "table" and db.minimap.minimapPos
    local angle = tonumber(saved) or tonumber(db and db.minimapAngle) or 225
    local dragging, wasDragged = false, false

    local function position()
        if minimapButton ~= control then
            return
        end
        local radians = math.rad(angle)
        local radiusX = Minimap:GetWidth() / 2 + 8
        local radiusY = Minimap:GetHeight() / 2 + 8
        control:ClearAllPoints()
        control:SetPoint("CENTER", Minimap, "CENTER", math.cos(radians) * radiusX, math.sin(radians) * radiusY)
    end

    local function cursorAngle()
        local x, y = GetCursorPosition()
        local scale = Minimap:GetEffectiveScale()
        local centerX, centerY = Minimap:GetCenter()
        if not centerX or not centerY then
            return
        end
        local deltaX, deltaY = x / scale - centerX, y / scale - centerY
        if deltaX == 0 and deltaY == 0 then
            return
        end
        local radians
        if deltaX == 0 then
            radians = deltaY > 0 and math.pi / 2 or -math.pi / 2
        else
            radians = math.atan(deltaY / deltaX)
            if deltaX < 0 then
                radians = radians + math.pi
            end
        end
        angle = math.deg(radians) % 360
        position()
    end

    local function finishDrag()
        if not dragging then
            return
        end
        dragging = false
        if db then
            db.minimapAngle = angle
            if type(db.minimap) ~= "table" then
                db.minimap = {}
            end
            db.minimap.minimapPos = angle
        end
    end

    control:SetScript("OnMouseDown", function(self, which)
        if which == "LeftButton" then
            wasDragged = false
        end
    end)
    control:SetScript("OnDragStart", function()
        dragging = true
        wasDragged = true
        GameTooltip:Hide()
        cursorAngle()
    end)
    control:SetScript("OnDragStop", finishDrag)
    control:SetScript("OnMouseUp", function(self, which)
        if which == "LeftButton" then
            finishDrag()
        end
    end)
    control:SetScript("OnUpdate", function()
        if dragging then
            cursorAngle()
            if not IsMouseButtonDown("LeftButton") then
                finishDrag()
            end
        end
    end)
    control:SetScript("OnClick", function(self, which)
        if which == "RightButton" or not wasDragged then
            openFromMinimap(which)
        end
        wasDragged = false
    end)
    control:SetScript("OnEnter", function(self)
        if dragging then
            return
        end
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetText("MaliMusicPlayer")
        if current and tracks[current] then
            GameTooltip:AddLine((playing and "Playing: " or "Stopped: ") .. safe(label(tracks[current])),
                1, 1, 1, true)
        end
        GameTooltip:AddLine("Left-click: open full player", 0.75, 0.85, 1)
        GameTooltip:AddLine("Right-click: open compact player", 0.75, 0.85, 1)
        GameTooltip:AddLine("Drag to reposition", 0.75, 0.85, 1)
        GameTooltip:Show()
    end)
    control:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    control:SetScript("OnHide", function()
        finishDrag()
        GameTooltip:Hide()
    end)
    Minimap:HookScript("OnSizeChanged", position)
    position()
    control:SetShown(not (db and type(db.minimap) == "table" and db.minimap.hide))
    trace(VERSION .. " minimap: custom fallback; LibDBIcon/LibDataBroker not loaded.")
end

local function createMinimapButton()
    if minimapButton or minimapRetryFrame then
        return
    end
    minimapRetryFrame = CreateFrame("Frame")
    minimapRetryFrame:RegisterEvent("ADDON_LOADED")
    minimapRetryFrame:SetScript("OnEvent", function()
        C_Timer.After(0, function()
            createStandardMinimapButton()
        end)
    end)
    C_Timer.After(0, function()
        if not createStandardMinimapButton() then
            createFallbackMinimapButton()
        end
    end)
end

-- Game Options Registration

local function openPlayerSettings()
    if SettingsPanel and SettingsPanel:IsShown() then
        SettingsPanel:Hide()
    end
    if InterfaceOptionsFrame and InterfaceOptionsFrame:IsShown() then
        InterfaceOptionsFrame:Hide()
    end
    if GameMenuFrame and GameMenuFrame:IsShown() then
        GameMenuFrame:Hide()
    end
    showTab("settings")
    setCompact(false)
end

local optionsRegistered = false

local function registerOptionsPanel()
    if optionsRegistered then
        return
    end
    local panel = CreateFrame("Frame", "MaliMusicPlayerOptionsPanel", UIParent)
    panel.name = "MaliMusicPlayer"
    panel:Hide()
    font(panel, "GameFontNormalLarge", 20, -20, 540):SetText("MaliMusicPlayer")
    font(panel, "GameFontHighlight", 20, -55, 540):SetText("Your music, in-game.")
    font(panel, "GameFontHighlightSmall", 20, -86, 540):SetText(
        "Open the player to manage your library, playback, and appearance settings."
    )
    button(panel, "Open Player Settings", 20, -135, 190, openPlayerSettings)
    font(panel, "GameFontDisableSmall", 20, -178, 540):SetText("Prefer a shortcut? Type /mmp to open the player.")
    if Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory then
        local category = Settings.RegisterCanvasLayoutCategory(panel, "MaliMusicPlayer")
        Settings.RegisterAddOnCategory(category)
        optionsRegistered = true
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(panel)
        optionsRegistered = true
    else
        say("Blizzard's AddOns settings registration is unavailable. /mmp still works.")
    end
end

-- Events and Saved Settings

local events = CreateFrame("Frame")
for _, event in ipairs({
    "ADDON_LOADED",
    "PLAYER_LOGIN",
    "LOADING_SCREEN_ENABLED",
    "LOADING_SCREEN_DISABLED",
    "CVAR_UPDATE",
    "PLAYER_LOGOUT",
}) do
    events:RegisterEvent(event)
end

events:SetScript("OnEvent", function(self, event, name)
    if event == "ADDON_LOADED" and name == "MaliMusicPlayer" then
        MaliMusicPlayerDB = MaliMusicPlayerDB or {}
        db = MaliMusicPlayerDB
        style.Init(db)
        db.uiStyle, db.maliFont = nil, nil
        if not db.secondaryMigrated then
            style.RenameColorKey("openPlace", "secondary")
            db.secondaryMigrated = true
        end
        trace("Startup: repeat=" .. tostring(db.repeatTrack) .. " shuffle=" .. tostring(db.shuffle))
        if not db.backgroundAudioDefault085 then
            db.backgroundAudioDefault085 = true
            SetCVar("Sound_EnableSoundWhenGameIsInBG", "1")
        end
        if db.compactOnClose == nil then
            db.compactOnClose = true
        end
        compactOnCloseCheck:SetChecked(db.compactOnClose and true or false)
        syncBackgroundAudio()
        db.compactBackground = opacity(db.compactBackground, 0, 0.85)
        db.compactTextOpacity = opacity(db.compactTextOpacity, 0.2, 0.85)
        db.compactButtonOpacity = opacity(db.compactButtonOpacity, 0.2, 0.75)
        db.fullPlayerOpacity = opacity(db.fullPlayerOpacity, 0.33, 1)
        local mode = db.compactScrollMode
        if mode ~= "loop" and mode ~= "bounce" and mode ~= "static" then
            db.compactScrollMode = "loop"
        end
        db.compactDefaults077 = true
        if db.compactTitleTooltip == nil then
            db.compactTitleTooltip = true
        end
        if db.compactElapsedOnly == nil then
            db.compactElapsedOnly = false
        end
        titleTooltipCheck:SetChecked(db.compactTitleTooltip and true or false)
        elapsedOnlyCheck:SetChecked(db.compactElapsedOnly and true or false)
        db.compactWidth = compactWidth(db.compactWidth)
        syncScrollMode()
        restorePosition(f, "position")
        restorePosition(compact, "compactPosition")
        applyCompactWidth(db.compactWidth)
        sync()
        rebuild()
        syncVolume()
        syncMusicToggle()
        opacityInitializing = true
        backgroundSlider:SetValue(db.compactBackground * 100)
        textSlider:SetValue(db.compactTextOpacity * 100)
        buttonSlider:SetValue(db.compactButtonOpacity * 100)
        fullOpacitySlider:SetValue(db.fullPlayerOpacity * 100)
        fullOpacitySlider.value:SetText(math.floor(db.fullPlayerOpacity * 100 + 0.5) .. "%")
        f:SetAlpha(db.fullPlayerOpacity)
        opacityInitializing = false
        style.Apply()
        style.Settle()
        if type(db.gameDurations70959) == "table" then
            db.gameDurations = db.gameDurations or {}
            for id, seconds in pairs(db.gameDurations70959) do
                db.gameDurations[id] = db.gameDurations[id] or seconds
            end
            db.gameDurations70959 = nil
        end
    elseif event == "PLAYER_LOGIN" then
        -- Every add-on has loaded by now, including MaliMusic with your playlist.
        local list = MaliMusicPlayerLibrary or {}
        local count = #list
        if mp3Count == 0 and count > 0 then
            for index = #tracks, 1, -1 do
                tracks[index + count] = tracks[index]
            end
            for index, track in ipairs(list) do
                tracks[index] = track
            end
            for _, place in ipairs(gamePlaces) do
                place.first, place.last = place.first + count, place.last + count
            end
            mp3Count = count
        end
        restoreSelection()
        rebuild()
        local gameText = #gamePlaces > 0 and (", " .. (#tracks - mp3Count) .. " game music tracks in "
            .. #gamePlaces .. " places") or ""
        say("v" .. VERSION .. ": " .. mp3Count .. " library tracks" .. gameText .. ". /mmp to open.")
        local state = library.companionState()
        if state == "disabled" or state == "outdated" then
            say(library.musicHelp():gsub("\n\n", " "))
        elseif state == "loaded" then
            -- MaliMusic.toc from before 1.1 isn't grouped under the player in the AddOns list.
            local getMetadata = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
            local ok, format = pcall(function()
                return getMetadata and getMetadata("MaliMusic", "X-MaliMusic-Format")
            end)
            if getMetadata and ok and (tonumber(format) or 0) < 2 then
                say("Tip: run the library updater once so MaliMusic shows under MaliMusicPlayer in the AddOns list.")
            end
        end
        registerOptionsPanel()
        createMinimapButton()
    elseif event == "LOADING_SCREEN_ENABLED" then
        loading = true
        gameMonitor.interrupted = true
    elseif event == "LOADING_SCREEN_DISABLED" then
        loading = false
        if playing then
            updateTime()
            C_Timer.After(1, function()
                if playing and not loading then
                    PlayMusic("Interface/AddOns/MaliMusicPlayer/Silence.ogg")
                end
            end)
        end
    elseif event == "CVAR_UPDATE" then
        syncBackgroundAudio()
        syncMusicToggle()
        if f:IsShown() then
            syncVolume()
        end
        for _, control in ipairs(compactButtons) do
            if control.hovered and GameTooltip:GetOwner() == control then
                showCompactButtonTooltip(control, control.tooltipCaption)
            end
        end
    elseif event == "PLAYER_LOGOUT" then
        playing = false
        stopHandle()
        StopMusic()
    end
end)

-- Playback Updates

local tick = 0
events:SetScript("OnUpdate", function(self, elapsed)
    if not playing or loading then
        return
    end
    tick = tick + elapsed
    if tick < 0.2 then
        return
    end
    tick = 0
    local blocked = audioBlock()
    if blocked then
        playbackFailure(current, nil, blocked)
        return
    end
    updateTime()
    local track = tracks[current]
    if track.fileDataID then
        if not gameMonitor.status or not soundHandle then
            return
        end
        if gameMonitor.status(soundHandle) then
            gameMonitor.seen = true
        elseif gameMonitor.seen or GetTime() - started > 3 then
            if gameMonitor.seen then
                -- Remember the length, unless a loading screen cut into this play.
                local observed = GetTime() - started
                if not gameMonitor.interrupted then
                    db.gameDurations = db.gameDurations or {}
                    db.gameDurations[track.fileDataID] = observed
                end
                trace(string.format("Game finish: id=%d observed=%.2fs clean=%s", track.fileDataID, observed,
                    tostring(not gameMonitor.interrupted)))
                advance(1, true)
            else
                trace("Game track never reported playing")
                playbackFailure(current, nil, "Playback failed")
            end
        end
        return
    end
    local duration = track.duration or 0
    if duration > 0 and GetTime() - started >= duration + 0.4 then
        advance(1, true)
    end
end)

-- Slash Commands

SLASH_MALIMUSICPLAYER1 = "/malimusicplayer"
SLASH_MALIMUSICPLAYER2 = "/mmp"
SLASH_MALIMUSICPLAYER3 = "/musicplayer"
SLASH_MALIMUSICPLAYER4 = "/malimusic"
SlashCmdList.MALIMUSICPLAYER = function(message)
    message = string.lower(strtrim(message or ""))
    if message == "compact" then
        setCompact(true)
    elseif message == "full" then
        showTab("library")
        setCompact(false)
    elseif message == "stop" then
        stop()
    elseif message == "next" then
        advance(1, false)
    elseif message == "prev" then
        advance(-1, false)
    elseif message == "play" then
        playSelected()
    elseif message == "game" then
        showTab("game")
        setCompact(false)
    else
        togglePlayer()
    end
end

-- Diagnostics

SLASH_MALIMUSICPLAYERDIAG1 = "/mmpdiag"
SlashCmdList.MALIMUSICPLAYERDIAG = function(message)
    message = string.lower(strtrim(message or ""))
    if message == "on" then
        diagnostics = true
        say("Audio diagnostics enabled for this session.")
    elseif message == "off" then
        diagnostics = false
        say("Audio diagnostics disabled.")
    elseif message == "dump" then
        for _, entry in ipairs(diagnosticLog) do
            say("[audio] " .. entry)
        end
        return
    elseif message == "fonts" then
        style.Diagnose(function(line) say("[fonts] " .. line) end)
        return
    elseif message ~= "status" and message ~= "" then
        say("/mmpdiag on | off | status | dump | fonts")
        return
    end
    local source = sourceOf(current or selected or 1)
    local history = histories[source]
    local place = tracks[current or selected or 0] and tracks[current or selected].place
    say("[audio] place=" .. (place and place.key or "-") .. " catalog=" .. tostring(catalog and catalog.build)
        .. " places=" .. #gamePlaces .. " isPlayingAPI=" .. tostring(gameMonitor.status ~= nil))
    say("[audio] source=" .. source .. " history=" .. history.position .. "/" .. #history
        .. " repeat=" .. tostring(db and db.repeatTrack) .. " shuffle=" .. tostring(db and db.shuffle)
        .. " retry=" .. tostring(retryTrack))
    say("[audio] volume=" .. musicVolume() .. " playing=" .. tostring(playing)
        .. " handle=" .. tostring(soundHandle) .. " track=" .. tostring(current)
        .. " selected=" .. tostring(selected) .. " allSound=" .. tostring(GetCVar("Sound_EnableAllSound"))
        .. " musicEnabled=" .. tostring(GetCVar("Sound_EnableMusic")))
end