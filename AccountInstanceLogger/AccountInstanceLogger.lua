-- NOTE: To reposition the lock button, edit LOCKBTNOFFSETXY below; avoid editing multiple file copies.

-- AccountInstanceLogger.lua

AccountInstanceLoggerDB = AccountInstanceLoggerDB or {}

AILWindow = AILWindow or nil

local AILLocked = false

local AUTOREMOVETHRESHOLD = 3600 -- seconds before an entry should expire

local AUTOCLEANINTERVAL = 3 -- seconds between automatic cleanups

local INSTANCELOGCOOLDOWN = 2 -- seconds between logs for the same instance/character

local lastInstanceLogState

-- Alert system variables for account-wide 4-run warning

local ACCOUNTFOURRUNALERTTHRESHOLD = 4 -- Number of runs that triggers the alert

local accountAlertCooldown = 600 -- 10 minutes cooldown between alerts

local lastAccountAlertTime = 0 -- When we last sent an account alert

-- Timer variables for separate updates
local cleanTicker = 0
local timeUpdateTicker = 0
local TIME_UPDATE_INTERVAL = 1 -- seconds between Time Left updates

-- NEW: LFG tracking variables
local LFG_TRACKING = {
    -- Format: ["YYYY-MM-DD"] = { [instanceKey] = true, ... }
    dailyInstances = {},
    lastResetCheckDate = nil,
    -- NEW: Active LFG sessions
    activeSessions = {}
}

local LFG_RESET_HOUR = 4 -- Server time (04:00) when LFG tracking resets daily
local LFG_TELEPORT_COOLDOWN = 900 -- 15 minutes cooldown for LFG teleports (900 seconds)

-- NEW: ICC teleporter suppression
local ICC_MAP_ID = 631 -- Icecrown Citadel map ID
local ICC_TELEPORTER_SUBZONES = {
    [4812] = true, -- The Lower Citadel
    [4813] = true, -- The Rampart of Skulls
    [4820] = true, -- Deathbringer's Rise
    [4821] = true, -- The Frost Queen's Lair
    [4822] = true, -- The Upper Reaches
    [4823] = true, -- Royal Quarters
    [4824] = true, -- The Frozen Throne
    [4825] = true, -- Frostmourne
    [0] = true,    -- Unknown/loading area (just in case)
}

------------------------------------------------------------
-- Helper Functions for LFG Tracking
------------------------------------------------------------

-- MOVE THIS FUNCTION UP - it was being called before definition
local function GetServerDate()
    -- Get current server time (handles DST properly)
    local hour, minute = GetGameTime()
    local year, month, day, hourLocal = CalendarGetDate()
    
    -- Adjust date if it's before 04:00 server time
    if hour < LFG_RESET_HOUR then
        -- It's still "yesterday" according to server reset time
        -- We need to calculate previous day
        local prevTime = time() - (24 * 3600)  -- 24 hours ago
        local dateInfo = date("*t", prevTime)
        return string.format("%04d-%02d-%02d", dateInfo.year, dateInfo.month, dateInfo.day)
    end
    
    return string.format("%04d-%02d-%02d", year, month, day)
end

local function CheckLFGReset()
    local currentDate = GetServerDate()
    
    -- Reset tracking if it's a new day
    if LFG_TRACKING.lastResetCheckDate ~= currentDate then
        LFG_TRACKING.dailyInstances = {}
        LFG_TRACKING.activeSessions = {}  -- Also clear active sessions
        LFG_TRACKING.lastResetCheckDate = currentDate
    end
end

local function IsLFGInstance(instanceType, mapID, name)
    -- Check if this is an LFG instance (Dungeon Finder/Raid Finder)
    if instanceType == "party" or instanceType == "raid" then
        -- Check if we're in LFG queue or recently completed LFG
        local inLFG = C_LFGInfo and C_LFGInfo.IsInLFGDungeon and C_LFGInfo.IsInLFGDungeon()
        
        -- Also check for LFG teleport cooldown (indicates we used LFG teleport)
        local teleportCooldown = GetLFGTeleportCooldown and GetLFGTeleportCooldown()
        
        -- Check instance name for LFG indicators
        local nameLower = name and name:lower() or ""
        local isRandom = nameLower:find("random") or nameLower:find("finder") or false
        
        -- Additional check: if player queued via LFG system recently
        local lfgStatus = LFGQueueFrame and LFGQueueFrame:IsShown()
        
        return inLFG or (teleportCooldown and teleportCooldown > 0) or isRandom or lfgStatus
    end
    return false
end

-- LFG session timeout - if out of instance longer than this, new session
local LFG_SESSION_TIMEOUT = 300 -- 5 minutes

-- UPDATED: Simpler LFG instance tracking to prevent duplicate logs for teleports
local function ShouldLogLFGInstance(charKey, instanceKey)
    CheckLFGReset()
    
    local now = GetNow()
    local dateKey = charKey .. ":" .. instanceKey .. ":" .. GetServerDate()
    
    -- Check daily tracking first
    local lastDailyLogTime = LFG_TRACKING.dailyInstances[dateKey]
    
    -- NEW: Track LFG sessions separately
    LFG_TRACKING.activeSessions = LFG_TRACKING.activeSessions or {}
    local sessionKey = charKey .. ":" .. instanceKey
    local session = LFG_TRACKING.activeSessions[sessionKey]
    
    if session then
        -- We have an active session for this instance
        
        -- Check if session is still valid (player hasn't been out too long)
        local timeSinceSessionStart = now - session.startTime
        
        if timeSinceSessionStart < 3600 then  -- Session valid for up to 1 hour
            -- Check if we're still in an instance
            local inInstance, instanceType = IsInInstance()
            
            if inInstance then
                -- Still in instance - suppress log (same session)
                -- Update last in instance time
                session.lastInInstanceTime = now
                return false
            else
                -- Not in instance - check how long we've been out
                local timeSinceLastInInstance = now - (session.lastInInstanceTime or session.startTime)
                
                if timeSinceLastInInstance < LFG_SESSION_TIMEOUT then
                    -- Been out less than timeout - still same session
                    return false
                else
                    -- Been out too long - end session and start new one
                    LFG_TRACKING.activeSessions[sessionKey] = {
                        startTime = now,
                        lastInInstanceTime = now
                    }
                    LFG_TRACKING.dailyInstances[dateKey] = now
                    return true
                end
            end
        else
            -- Session expired - start new one
            LFG_TRACKING.activeSessions[sessionKey] = {
                startTime = now,
                lastInInstanceTime = now
            }
            LFG_TRACKING.dailyInstances[dateKey] = now
            return true
        end
    else
        -- No active session - start one
        LFG_TRACKING.activeSessions[sessionKey] = {
            startTime = now,
            lastInInstanceTime = now
        }
        LFG_TRACKING.dailyInstances[dateKey] = now
        return true
    end
end

-- NEW: Function to check if this is an ICC internal teleport
local function IsICCInternalTeleport(mapID, subZoneID)
    return mapID == ICC_MAP_ID and (ICC_TELEPORTER_SUBZONES[subZoneID] or false)
end

------------------------------------------------------------
-- Popup Functions
------------------------------------------------------------

local function AIL_ConfirmDeleteRun(ck, idx, run)
    if not ck or not idx then return end
    
    local displayName = ck
    if run and run.class then
        local color = RAID_CLASS_COLORS and RAID_CLASS_COLORS[run.class]
        if color then
            local r, g, b = color.r or 1, color.g or 1, color.b or 1
            local hex = string.format("|cff%02x%02x%02x", r * 255, g * 255, b * 255)
            displayName = hex .. ck .. "|r"
        end
    end
    
    local tstr
    if run and type(run.time) == "number" then
        tstr = date("%Y-%m-%d %H:%M:%S", run.time)
    elseif run and run.time then
        tstr = tostring(run.time)
    else
        tstr = "Unknown"
    end
    
    local inst = (run and run.instance) and run.instance or "Unknown"
    local msg = "Delete this entry?\n\n" .. displayName .. "\n" .. tstr .. "\n" .. inst
    
    StaticPopupDialogs = StaticPopupDialogs or {}
    StaticPopupDialogs["AIL_CONFIRM_DELETE_RUN"] = {
        text = msg,
        button1 = YES,
        button2 = NO,
        OnAccept = function()
            local data = AccountInstanceLoggerDB.characters and AccountInstanceLoggerDB.characters[ck]
            if data and data.runs and data.runs[idx] then
                table.remove(data.runs, idx)
            end
            if AILWindow and AILWindow.RefreshFunc then
                AILWindow.RefreshFunc()
            end
        end,
        OnCancel = function() end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
    }
    StaticPopup_Show("AIL_CONFIRM_DELETE_RUN")
end

local function AIL_ConfirmClearAll()
    StaticPopupDialogs = StaticPopupDialogs or {}
    StaticPopupDialogs["AIL_CONFIRM_CLEAR_ALL"] = {
        text = "Are you sure you want to clear all entries?",
        button1 = YES,
        button2 = NO,
        OnAccept = function()
            -- Clear everything (all characters + accountRuns)
            AccountInstanceLoggerDB.characters = nil
            AccountInstanceLoggerDB.accountRuns = nil
            DEFAULT_CHAT_FRAME:AddMessage("AIL: Reset instance log for this account.")
            if AILWindow and AILWindow.RefreshFunc then
                AILWindow.RefreshFunc()
            end
        end,
        OnCancel = function() end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
    }
    StaticPopup_Show("AIL_CONFIRM_CLEAR_ALL")
end

------------------------------------------------------------
-- Utility: character key, time helpers
------------------------------------------------------------

local function GetCharKey()
    local name = UnitName("player")
    local realm = GetRealmName()
    return name .. "-" .. realm
end

local function EnsureCharTable()
    AccountInstanceLoggerDB.characters = AccountInstanceLoggerDB.characters or {}
    local key = GetCharKey()
    AccountInstanceLoggerDB.characters[key] = AccountInstanceLoggerDB.characters[key] or { runs = {}, firstInstanceTime = nil }
    return AccountInstanceLoggerDB.characters[key], key
end

local function GetNow()
    return time()
end

------------------------------------------------------------
-- Core logic: logging and legacy first-hour helpers
------------------------------------------------------------

local function ParseTimeValue(v)
    if type(v) == "number" then return v end
    if type(v) ~= "string" then return nil end
    
    -- Try to parse "YYYY-MM-DD HH:MM"
    local year, month, day, hour, min = v:match("(%d+)%-(%d+)%-(%d+)%s+(%d+):(%d+)")
    if not year then return nil end
    
    local t = time({
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = tonumber(hour),
        min = tonumber(min),
        sec = 0,
    })
    return t
end

local function IsWithinFirstHour(runTime, firstTime)
    local rt = ParseTimeValue(runTime)
    local ft = ParseTimeValue(firstTime)
    if not rt or not ft then return false end
    return (rt - ft) <= 3600
end

-- NEW: Function to check if account-wide runs reach 4 within first hour
local function CheckAccountFourRunAlert()
    if not AccountInstanceLoggerDB.accountRuns or #AccountInstanceLoggerDB.accountRuns < ACCOUNTFOURRUNALERTTHRESHOLD then
        return false
    end
    
    -- Don't alert if we already alerted recently
    if (GetNow() - lastAccountAlertTime) < accountAlertCooldown then
        return false
    end
    
    -- Find the earliest account run time
    local earliestTime = nil
    for _, run in ipairs(AccountInstanceLoggerDB.accountRuns) do
        if run.time then
            local runTime = ParseTimeValue(run.time)
            if runTime then
                if (not earliestTime) or (runTime < earliestTime) then
                    earliestTime = runTime
                end
            end
        end
    end
    
    if not earliestTime then return false end
    
    -- Count runs within first hour from earliest run
    local countWithinFirstHour = 0
    for _, run in ipairs(AccountInstanceLoggerDB.accountRuns) do
        if run.time and IsWithinFirstHour(run.time, earliestTime) then
            countWithinFirstHour = countWithinFirstHour + 1
        end
    end
    
    return countWithinFirstHour >= ACCOUNTFOURRUNALERTTHRESHOLD
end

-- NEW: Function to send account-wide alert message
local function SendAccountFourRunAlert()
    local now = GetNow()
    
    -- Find earliest account run time
    local earliestTime = nil
    for _, run in ipairs(AccountInstanceLoggerDB.accountRuns) do
        if run.time then
            local runTime = ParseTimeValue(run.time)
            if runTime then
                if (not earliestTime) or (runTime < earliestTime) then
                    earliestTime = runTime
                end
            end
        end
    end
    
    if not earliestTime then return end
    
    local timeLeftInHour = 3600 - (now - earliestTime)
    local minutesLeft = math.floor(timeLeftInHour / 60)
    local secondsLeft = math.floor(timeLeftInHour % 60)
    
    local countWithinFirstHour = 0
    for _, run in ipairs(AccountInstanceLoggerDB.accountRuns) do
        if run.time and IsWithinFirstHour(run.time, earliestTime) then
            countWithinFirstHour = countWithinFirstHour + 1
        end
    end
    
    DEFAULT_CHAT_FRAME:AddMessage("|cFFFF0000ACCOUNT WARNING|r Account has completed |cFFFFFF00" .. countWithinFirstHour .. "|r instances within the first hour!", 1, 1, 0)
    DEFAULT_CHAT_FRAME:AddMessage("|cFFFF0000ACCOUNT WARNING|r Time remaining |cFFFFFF00" .. minutesLeft .. "m " .. secondsLeft .. "s|r", 1, 1, 0)
    
    lastAccountAlertTime = now
end

local function LogInstanceEntry(instanceName, difficultyID, instanceType)
    local charData = EnsureCharTable()
    local now = GetNow()
    
    if not charData.firstInstanceTime then
        charData.firstInstanceTime = now
    end
    
    local _, classToken = UnitClass("player") -- e.g. "PALADIN"
    
    table.insert(charData.runs, {
        time = now,
        instance = instanceName,
        difficulty = difficultyID,
        instanceType = instanceType,
        character = GetCharKey(),
        class = classToken,
    })
    
    AccountInstanceLoggerDB.accountRuns = AccountInstanceLoggerDB.accountRuns or {}
    table.insert(AccountInstanceLoggerDB.accountRuns, charData.runs[#charData.runs])
    
    if CheckAccountFourRunAlert() then
        SendAccountFourRunAlert()
    end
end

-- NOW returns all runs, not just first-hour
local function GetRunsWithinHour(charKey)
    local data = AccountInstanceLoggerDB.characters and AccountInstanceLoggerDB.characters[charKey]
    if not data then return {}, 0 end
    
    local list, count = {}, 0
    for _, run in ipairs(data.runs) do
        table.insert(list, run)
        count = count + 1
    end
    
    return list, count
end

local function GetRunsWithinHourAccount()
    local result, total = {}, 0
    if not AccountInstanceLoggerDB.characters then
        return result, 0
    end
    
    for key, data in pairs(AccountInstanceLoggerDB.characters) do
        local runs, count = GetRunsWithinHour(key)
        if count > 0 then
            result[key] = runs
            total = total + count
        end
    end
    
    return result, total
end

local function RemoveExpiredRuns(list, cutoff)
    if not list then return false end
    local removed = false
    for i = #list, 1, -1 do
        local run = list[i]
        if run then
            local runTime = run.time
            if type(runTime) ~= "number" then
                runTime = ParseTimeValue(runTime)
            end
            if runTime and runTime < cutoff then
                table.remove(list, i)
                removed = true
            end
        end
    end
    return removed
end

local function CleanOldRuns()
    local cutoff = GetNow() - AUTOREMOVETHRESHOLD
    local removedAny = false
    
    if AccountInstanceLoggerDB.characters then
        for _, charData in pairs(AccountInstanceLoggerDB.characters) do
            if charData.runs then
                if RemoveExpiredRuns(charData.runs, cutoff) then
                    removedAny = true
                end
                if #charData.runs == 0 then
                    charData.firstInstanceTime = nil
                elseif charData.runs[1] and charData.runs[1].time then
                    charData.firstInstanceTime = charData.runs[1].time
                end
            end
        end
    end
    
    if AccountInstanceLoggerDB.accountRuns then
        if RemoveExpiredRuns(AccountInstanceLoggerDB.accountRuns, cutoff) then
            removedAny = true
        end
    end
    
    return removedAny
end

local function BuildInstanceCooldownKey(mapID, name, difficultyID)
    if mapID and mapID > 0 then
        return tostring(mapID) .. ":" .. tostring(difficultyID or 0)
    end
    local safeName = (name and name ~= "") and name or "unknown"
    return safeName .. ":" .. tostring(difficultyID or 0)
end

local function ShouldLogInstance(charKey, instanceKey, isLFGInstance, isICCInternalTeleport)
    local now = GetNow()
    
    -- Apply the 2-second spam cooldown for all instances
    local state = lastInstanceLogState and lastInstanceLogState[charKey]
    if state and state.instanceKey == instanceKey and (now - (state.time or 0)) < INSTANCELOGCOOLDOWN then
        return false
    end
    
    -- NEW: Suppress ICC internal teleports
    if isICCInternalTeleport then
        return false
    end
    
    -- NEW: Special handling for LFG instances
    if isLFGInstance then
        return ShouldLogLFGInstance(charKey, instanceKey)
    end
    
    -- For regular instances: always log (no daily restriction)
    lastInstanceLogState = lastInstanceLogState or {}
    lastInstanceLogState[charKey] = { instanceKey = instanceKey, time = now }
    return true
end

local function DifficultyTag(difficultyID, instanceType)
    if instanceType == "raid" then
        return "|cFFFF0000Raid|r" -- red
    end
    if difficultyID == 2 then
        return "|cFFFF7F00Heroic|r" -- orange
    end
    return "|cFFFFFFFFNormal|r" -- white
end

------------------------------------------------------------
-- Reset logic (per-character and account-wide)
------------------------------------------------------------

local function ResetCharacterDataCharKey(charKey)
    AccountInstanceLoggerDB.characters = AccountInstanceLoggerDB.characters or {}
    if not charKey then charKey = GetCharKey() end
    AccountInstanceLoggerDB.characters[charKey] = { runs = {}, firstInstanceTime = nil }
    DEFAULT_CHAT_FRAME:AddMessage("AIL: Reset instance log for " .. charKey .. ".")
end

local function ResetCharacterData()
    ResetCharacterDataCharKey(GetCharKey())
end

local function ResetAccountData()
    AccountInstanceLoggerDB.characters = nil
    AccountInstanceLoggerDB.accountRuns = nil
    DEFAULT_CHAT_FRAME:AddMessage("AIL: Reset instance log for this account.")
end

------------------------------------------------------------
-- UI: fixed-size window with scrollable rows
------------------------------------------------------------

local ROWHEIGHT = 18
local ROWPADDING = 2

local function CreateRow(parent, index)
    local row = CreateFrame("Frame", nil, parent)
    row:SetHeight(ROWHEIGHT)
    
    if index == 1 then
        row:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
        row:SetPoint("TOPRIGHT", parent, "TOPRIGHT", 0, 0)
    else
        row:SetPoint("TOPLEFT", parent.rows[index - 1], "BOTTOMLEFT", 0, -ROWPADDING)
        row:SetPoint("TOPRIGHT", parent.rows[index - 1], "BOTTOMRIGHT", 0, -ROWPADDING)
    end
    
    row.resetButton = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.resetButton:SetSize(14, ROWHEIGHT - 2)
    row.resetButton:SetPoint("LEFT", row, "LEFT", 0, 0)
    row.resetButton:SetText("X")
    
    local xfs = row.resetButton:GetFontString()
    if xfs then
        xfs:ClearAllPoints()
        xfs:SetPoint("CENTER", row.resetButton, "CENTER", 0, 0.75) -- raise text; try 1..4
    end
    
    local xfs = row.resetButton:GetFontString()
    if xfs then
        local fontPath, _, fontFlags = xfs:GetFont()
        xfs:SetFont(fontPath, 12, fontFlags) -- <-- change 12 to your desired X size
    end
    
    row.resetButton:SetScript("OnClick", function(self)
        local ck = row.charKey
        local idx = row.runIndex
        if ck and idx then
            local data = AccountInstanceLoggerDB.characters and AccountInstanceLoggerDB.characters[ck]
            local run = data and data.runs and data.runs[idx]
            AIL_ConfirmDeleteRun(ck, idx, run)
        end
    end)
    
    row.charFS = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.charFS:SetPoint("LEFT", row, "LEFT", 4, 0)
    row.charFS:SetJustifyH("LEFT")
    
    row.timeFS = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.timeFS:SetJustifyH("LEFT")
    
    row.instFS = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.instFS:SetJustifyH("LEFT")
    
    row.diffFS = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    row.diffFS:SetJustifyH("RIGHT")
    
    -- Divider line below the column titles (header row only)
    row.headerLine = row:CreateTexture(nil, "ARTWORK")
    row.headerLine:SetTexture("Interface\\Buttons\\WHITE8X8")
    row.headerLine:SetVertexColor(0.55, 0.55, 0.55, 0.65)
    row.headerLine:SetHeight(1)
    row.headerLine:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 2, -1)
    row.headerLine:SetPoint("BOTTOMRIGHT", row.resetButton, "BOTTOMRIGHT", 466, -1)
    row.headerLine:Hide()
    
    -- Divider line between entries (shown only when there is another row below)
    row.entryLine = row:CreateTexture(nil, "ARTWORK")
    row.entryLine:SetTexture("Interface\\Buttons\\WHITE8X8")
    row.entryLine:SetVertexColor(0.55, 0.55, 0.55, 0.25)
    row.entryLine:SetHeight(1)
    row.entryLine:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 2, -2)
    row.entryLine:SetPoint("BOTTOMRIGHT", row.resetButton, "BOTTOMRIGHT", 0, -2)
    row.entryLine:Hide()
    
    parent.rows[index] = row
    return row
end

-- New helper function to calculate account time left text
local function GetAccountTimeLeftText()
    if not AccountInstanceLoggerDB.accountRuns or #AccountInstanceLoggerDB.accountRuns == 0 then
        return "No runs recorded", "|cFFFFFFFF"
    end
    
    -- Find the earliest account run time
    local earliestTime = nil
    for _, run in ipairs(AccountInstanceLoggerDB.accountRuns) do
        if run.time then
            local runTime = ParseTimeValue(run.time)
            if runTime then
                if (not earliestTime) or (runTime < earliestTime) then
                    earliestTime = runTime
                end
            end
        end
    end
    
    if not earliestTime then
        return "Time unknown", "|cFFFFFFFF"
    end
    
    local now = GetNow()
    local timeLeftInHour = 3600 - (now - earliestTime)
    
    if timeLeftInHour <= 0 then
        return "First hour expired", "|cFFFFFFFF"
    end
    
    local minutesLeft = math.floor(timeLeftInHour / 60)
    local secondsLeft = math.floor(timeLeftInHour % 60)
    
    local timeStr = string.format("Time left: %02d:%02d", minutesLeft, secondsLeft)
    
    -- NEW: Color logic for 4:59 or less
    local totalSecondsLeft = minutesLeft * 60 + secondsLeft
    local colorCode = "|cFFFFFFFF" -- default white
    
    if totalSecondsLeft <= (4 * 60 + 59) then -- 4:59 or less
        colorCode = "|cFF00FF00" -- green
    end
    
    return timeStr, colorCode
end

local function CreateWindow()
    if AILWindow then
        AILWindow:Show()
        return
    end
    
    local f = CreateFrame("Frame", "AILWindow", UIParent)
    f:SetSize(565, 310)
    f:SetPoint("CENTER")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetFrameStrata("DIALOG")
    f:SetFrameLevel(100)
    f:SetClampedToScreen(true)
    
    f:SetScript("OnDragStart", function(self)
        if not AILLocked then
            self:StartMoving()
        end
    end)
    
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    
    -- FIX: remove resizing ability (fixed window size)
    f:SetResizable(false)
    
    f:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true,
        tileSize = 32,
        edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 }
    })
    f:SetBackdropColor(0, 0, 0, 0.8)
    
    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    do
        local fontPath = title:GetFont()
        title:SetFont(fontPath, 16) -- adjust title size here if desired
    end
    title:SetPoint("TOPLEFT", 16, -11)
    title:SetText("Account Instance Logger")
    f.title = title
    
    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -5, -5)
    close:SetScript("OnClick", function() f:Hide() end)
    
    -- Lock button kept next to the close X (TGA padlock icons)
    local LOCKBTNSIZE = 32
    local LOCKBTNOFFSETX = 11
    local LOCKBTNOFFSETY = 0
    local lockBtn = CreateFrame("Button", nil, f)
    lockBtn:SetSize(LOCKBTNSIZE, LOCKBTNSIZE)
    lockBtn:SetPoint("TOPRIGHT", close, "TOPLEFT", LOCKBTNOFFSETX, LOCKBTNOFFSETY)
    
    lockBtn.icon = lockBtn:CreateTexture(nil, "ARTWORK")
    lockBtn.icon:SetAllPoints(lockBtn)
    
    -- Highlight like the close "X" (tight to the button, not a big square glow)
    local hl = lockBtn:CreateTexture(nil, "HIGHLIGHT")
    hl:SetTexture("Interface\\Buttons\\UI-Panel-MinimizeButton-Highlight")
    hl:SetAllPoints(lockBtn)
    lockBtn:SetHighlightTexture(hl)
    
    local function UpdateLockVisual()
        local pathLocked = "Interface\\AddOns\\AccountInstanceLogger\\Media\\padlock_locked.blp"
        local pathUnlocked = "Interface\\AddOns\\AccountInstanceLogger\\Media\\padlock_unlocked.blp"
        lockBtn.icon:SetTexture("Interface\\Icons\\INV_Misc_Key_03") -- fallback visible icon
        if AILLocked then
            lockBtn.icon:SetTexture(pathLocked)
        else
            lockBtn.icon:SetTexture(pathUnlocked)
        end
        lockBtn.icon:SetTexCoord(0, 1, 0, 1)
        lockBtn.icon:SetVertexColor(1, 1, 1, 1)
        lockBtn.icon:SetAlpha(1)
        lockBtn.icon:SetDrawLayer("OVERLAY", 7)
    end
    
    lockBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHORRIGHT")
        GameTooltip:SetText(AILLocked and "Unlock Window" or "Lock Window", 1, 1, 1)
        GameTooltip:Show()
    end)
    
    lockBtn:SetScript("OnLeave", function(self)
        GameTooltip:Hide()
    end)
    
    lockBtn:SetScript("OnClick", function(self)
        AILLocked = not AILLocked
        UpdateLockVisual()
    end)
    
    UpdateLockVisual()
    f.lockButton = lockBtn
    
    -- Header divider line (separates title area from summary text)
    local headerDivider = f:CreateTexture(nil, "ARTWORK")
    headerDivider:SetTexture("Interface\\Buttons\\WHITE8X8")
    headerDivider:SetVertexColor(0.06, 0.06, 0.06, 0.35)
    headerDivider:SetHeight(3)
    headerDivider:SetPoint("TOPLEFT", f, "TOPLEFT", 11, -30)
    headerDivider:SetPoint("TOPRIGHT", f, "TOPRIGHT", -11, -30)
    f.headerDivider = headerDivider
    
    -- NEW: Darker shade behind the top header strip (top border down to headerDivider)
    local topHeaderShade = f:CreateTexture(nil, "BACKGROUND")
    topHeaderShade:SetTexture("Interface\\Buttons\\WHITE8X8")
    topHeaderShade:SetVertexColor(0, 0, 0, 0.45) -- adjust alpha (last number) to make darker/lighter
    topHeaderShade:SetPoint("TOPLEFT", f, "TOPLEFT", 11, -6)
    topHeaderShade:SetPoint("TOPRIGHT", f, "TOPRIGHT", -11, -6)
    topHeaderShade:SetPoint("BOTTOMLEFT", headerDivider, "TOPLEFT", 0, 0)
    topHeaderShade:SetPoint("BOTTOMRIGHT", headerDivider, "TOPRIGHT", 0, 0)
    f.topHeaderShade = topHeaderShade
    
    -- FIX: removed the resize grabber (no adjustable window)
    -- (previously: local resizer = CreateFrame("Button", nil, f) ... f.resizer = resizer)
    
    f.summary1 = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.summary1:SetPoint("TOPLEFT", 16, -34)
    f.summary1:SetJustifyH("LEFT")
    
    f.summary2 = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.summary2:SetPoint("TOPLEFT", f.summary1, "BOTTOMLEFT", 0, -2)
    f.summary2:SetJustifyH("LEFT")
    
    -- Right-side timer in summary header
    f.summaryTimer = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.summaryTimer:SetPoint("TOPRIGHT", -16, -34)
    f.summaryTimer:SetJustifyH("RIGHT")
    
    -- Yellow divider line directly below summary2 and above column titles
    local columnsHeaderDivider = f:CreateTexture(nil, "ARTWORK")
    columnsHeaderDivider:SetTexture("Interface\\Buttons\\WHITE8X8")
    columnsHeaderDivider:SetVertexColor(1.00, 0.82, 0.00, 0.40) -- yellow/gold
    columnsHeaderDivider:SetHeight(2)
    columnsHeaderDivider:SetPoint("TOPLEFT", f, "TOPLEFT", 12.75, -62)
    columnsHeaderDivider:SetPoint("TOPRIGHT", f, "TOPRIGHT", -12.50, -62)
    f.columnsHeaderDivider = columnsHeaderDivider
    
    local scroll = CreateFrame("ScrollFrame", "AILScroll", f, "UIPanelScrollFrameTemplate")
    -- Keep column titles below the new yellow divider
    scroll:SetPoint("TOPLEFT", 16, -70)
    scroll:SetPoint("BOTTOMRIGHT", -35, 12)
    
    local content = CreateFrame("Frame", "AILContent", scroll)
    content:SetSize(515, 1)
    scroll:SetScrollChild(content)
    content.rows = {}
    
    f.scroll = scroll
    f.content = content
    
    -- Clear All button (bottom-left)
    local clearAllBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    clearAllBtn:SetSize(55, 15)
    clearAllBtn:ClearAllPoints()
    clearAllBtn:SetPoint("BOTTOMRIGHT", scroll, "BOTTOMRIGHT", 0, 0)
    clearAllBtn:SetText("Clear All")
    
    local fs = clearAllBtn:GetFontString()
    if fs then
        local fontPath, _, fontFlags = fs:GetFont()
        fs:SetFont(fontPath, 9, fontFlags)
    end
    
    clearAllBtn:SetScript("OnClick", function()
        AIL_ConfirmClearAll()
    end)
    
    f.clearAllBtn = clearAllBtn
    
    AILWindow = f
end

local function RefreshWindow()
    if not AILWindow or not AILWindow.content then return end
    
    local f = AILWindow
    local content = f.content
    local charKey = GetCharKey()
    
    local runs, count = GetRunsWithinHour(charKey)
    local accountRuns, total = GetRunsWithinHourAccount()
    
    local allRuns = {}
    for i, run in ipairs(runs) do
        table.insert(allRuns, { charKey = charKey, run = run, index = i })
    end
    
    for key, list in pairs(accountRuns) do
        if key ~= charKey then
            for i, run in ipairs(list) do
                table.insert(allRuns, { charKey = key, run = run, index = i })
            end
        end
    end
    
    table.sort(allRuns, function(a, b)
        return (a.run.time or 0) > (b.run.time or 0)
    end)
    
    local function ColorForRuns(n)
        if n >= 5 then
            return "|cFFFF0000" -- red
        elseif n == 4 then
            return "|cFFFFFF00" -- yellow
        elseif n >= 1 then
            return "|cFF00FF00" -- green
        else
            return "|cFFFFFFFF" -- white (0 runs)
        end
    end
    
    local c1 = ColorForRuns(count)
    local c2 = ColorForRuns(total)
    
    f.summary1:SetText(string.format("Character %s Runs in first hour: %s%d|r", charKey, c1, count))
    f.summary2:SetText(string.format("Account total (all chars) in first hour: %s%d|r", c2, total))
    
    -- UPDATED: Get both the time text and color code
    local timeLeftText, timeLeftColor = GetAccountTimeLeftText()
    if f.summaryTimer then
        f.summaryTimer:SetText(timeLeftColor .. timeLeftText .. "|r")
    end
    
    local width = f:GetWidth()
    
    -- Keep column layout fixed (do NOT spread columns when window is wider)
    -- If you ever want "shrink when smaller, but never grow when larger", use:
    -- local scale = math.min(1, width / 570)
    local scale = 1
    
    -- Dedicated X column (delete button) moved to the RIGHT of Difficulty
    local XCOL_W = 18 * scale -- reserved width for the X column
    
    -- Column X positions (no longer shifted by X column on the left)
    local COLXCHAR = 4
    local COLXTIME = (147 * scale)
    local COLXINST = (275 * scale)
    local COLXDIFF = (435 * scale)
    local COLXX = 498  -- fixed X-column position inside the row (tweak 490-510 if needed)
    
    if content.rows then
        for _, row in ipairs(content.rows) do
            row:Hide()
            row.charKey = nil
            row.runIndex = nil
        end
    else
        content.rows = {}
    end
    
    local function ensureRow(index)
        if not content.rows[index] then
            content.rows[index] = CreateRow(content, index)
        end
        return content.rows[index]
    end
    
    local rowIndex = 1
    local yOffset = 0
    
    local header = ensureRow(rowIndex)
    -- Header row: hide the X column button (removes the square in the header only)
    header.resetButton:Hide()
    header.resetButton:EnableMouse(false)
    header.resetButton:SetText("")
    header.resetButton:ClearAllPoints()
    
    -- FIX: Re-anchor the header divider line so it ends at the X column on the right,
    -- even though the header resetButton is hidden.
    if header.headerLine then
        header.headerLine:ClearAllPoints()
        header.headerLine:SetPoint("BOTTOMLEFT", header, "BOTTOMLEFT", 2, -1)
        -- End the line at the start of the X column, plus the X column width (so it reaches the right edge of the X button area)
        header.headerLine:SetPoint("BOTTOMRIGHT", header, "BOTTOMLEFT", COLXX + XCOL_W, -1)
    end
    
    header.charKey = nil
    header.runIndex = nil
    header.charFS:SetPoint("LEFT", header, "LEFT", COLXCHAR, 0)
    header.charFS:SetText("Character")
    header.timeFS:SetPoint("LEFT", header, "LEFT", COLXTIME, 0)
    header.timeFS:SetText("Time")
    header.instFS:SetPoint("LEFT", header, "LEFT", COLXINST, 0)
    header.instFS:SetText("Instance")
    header.diffFS:SetPoint("LEFT", header, "LEFT", COLXDIFF, 0)
    header.diffFS:SetText("Difficulty")
    header:Show()
    if header.headerLine then header.headerLine:Show() end
    if header.entryLine then header.entryLine:Hide() end
    
    rowIndex = rowIndex + 1
    yOffset = yOffset - ROWHEIGHT - ROWPADDING
    
    for i, entry in ipairs(allRuns) do
        local row = ensureRow(rowIndex)
        row.charKey = entry.charKey
        row.runIndex = entry.index
        
        row.resetButton:Show()
        row.resetButton:EnableMouse(true)
        
        row.charFS:ClearAllPoints()
        row.charFS:SetPoint("LEFT", row, "LEFT", COLXCHAR, 0)
        
        local displayName = entry.charKey
        if entry.run.class then
            local color = RAID_CLASS_COLORS and RAID_CLASS_COLORS[entry.run.class]
            if color then
                local r, g, b = color.r or 1, color.g or 1, color.b or 1
                local hex = string.format("|cff%02x%02x%02x", r * 255, g * 255, b * 255)
                displayName = hex .. entry.charKey .. "|r"
            end
        end
        
        row.charFS:SetText(displayName)
        
        row.timeFS:ClearAllPoints()
        row.timeFS:SetPoint("LEFT", row, "LEFT", COLXTIME, 0)
        local tstr
        if type(entry.run.time) == "number" then
            tstr = date("%Y-%m-%d %H:%M:%S", entry.run.time)
        else
            tstr = tostring(entry.run.time)
        end
        row.timeFS:SetText(tstr)
        
        row.instFS:ClearAllPoints()
        row.instFS:SetPoint("LEFT", row, "LEFT", COLXINST, 0)
        row.instFS:SetText(entry.run.instance or "Unknown")
        
        row.diffFS:ClearAllPoints()
        row.diffFS:SetPoint("LEFT", row, "LEFT", COLXDIFF, 0)
        row.diffFS:SetText(DifficultyTag(entry.run.difficulty or 0, entry.run.instanceType))
        
        -- Move the X button column to the right of Difficulty
        row.resetButton:ClearAllPoints()
        row.resetButton:SetPoint("LEFT", row, "LEFT", COLXX, 0)
        
        -- Only show a divider when there is another entry below this one
        if row.headerLine then row.headerLine:Hide() end
        if row.entryLine then
            if i < #allRuns then
                row.entryLine:Show()
            else
                row.entryLine:Hide()
            end
        end
        
        row:Show()
        rowIndex = rowIndex + 1
        yOffset = yOffset - ROWHEIGHT - ROWPADDING
    end
    
    content:SetHeight(math.max(250, -yOffset + 20))
end

if AILWindow then
    AILWindow.RefreshFunc = RefreshWindow
end

local function ShowWindow()
    CreateWindow()
    AILWindow.RefreshFunc = RefreshWindow
    RefreshWindow()
    AILWindow:Show()
    AILWindow:Raise()
end

------------------------------------------------------------
-- Event handling: log on instance entry (incl. walk-ins)
------------------------------------------------------------

local frame = CreateFrame("Frame")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
frame:RegisterEvent("PLAYER_DIFFICULTY_CHANGED")

local lastInInstance = false
local lastInstanceID = nil
local suppressInitialLog = true

local function CheckAndLogInstance()
    local inInstance, instanceType = IsInInstance()
    
    if suppressInitialLog then
        suppressInitialLog = false
        if inInstance then
            local name, _, difficultyID, _, _, _, _, mapID = GetInstanceInfo()
            local charKey = GetCharKey()
            local instanceKey = BuildInstanceCooldownKey(mapID, name, difficultyID)
            lastInstanceLogState = lastInstanceLogState or {}
            lastInstanceLogState[charKey] = { instanceKey = instanceKey, time = GetNow() }
            lastInInstance = true
            lastInstanceID = mapID
            return
        end
    end
    
    if not inInstance then
        if lastInInstance then
            lastInstanceID = nil
        end
        lastInInstance = false
        return
    end
    
    local name, _, difficultyID, _, _, _, _, mapID, _, _, _, subZoneID = GetInstanceInfo()
    local charKey = GetCharKey()
    local instanceKey = BuildInstanceCooldownKey(mapID, name, difficultyID)
    
    -- Check if this is an LFG instance
    local isLFGInstance = IsLFGInstance(instanceType, mapID, name)
    
    -- NEW: Check if this is an ICC internal teleport
    local isICCInternalTeleport = IsICCInternalTeleport(mapID, subZoneID)
    
    -- IMPROVED: Check if player is dead or a ghost - suppress logging if dead
    local isDead = UnitIsDead("player")
    local isGhost = UnitIsGhost("player")
    
    if isDead or isGhost then
        -- If player is dead/ghost, don't log the instance entry
        -- Also update the last instance state to prevent logging when they rez
        lastInstanceLogState = lastInstanceLogState or {}
        lastInstanceLogState[charKey] = { instanceKey = instanceKey, time = GetNow() }
        return
    end
    
    -- NEW: Use ShouldLogInstance with LFG and ICC teleport detection
    if name and name ~= "" and ShouldLogInstance(charKey, instanceKey, isLFGInstance, isICCInternalTeleport) then
        LogInstanceEntry(name, difficultyID or 0, instanceType)
    end
    
    lastInInstance = true
    lastInstanceID = mapID
end

frame:SetScript("OnEvent", function(self, event, ...)
    if event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" or event == "PLAYER_DIFFICULTY_CHANGED" then
        CheckAndLogInstance()
    end
end)

frame:SetScript("OnUpdate", function(self, elapsed)
    -- Handle automatic cleanup timer (every 3 seconds)
    cleanTicker = cleanTicker + elapsed
    if cleanTicker >= AUTOCLEANINTERVAL then
        cleanTicker = 0
        local cleaned = CleanOldRuns()
        if cleaned and AILWindow and AILWindow.RefreshFunc and AILWindow:IsShown() then
            AILWindow.RefreshFunc()
        end
    end
    
    -- Handle Time Left update timer (every 1 second)
    timeUpdateTicker = timeUpdateTicker + elapsed
    if timeUpdateTicker >= TIME_UPDATE_INTERVAL then
        timeUpdateTicker = 0
        
        -- Update only the timer text live while the window is open
        -- UPDATED: Get both the time text and color code
        if AILWindow and AILWindow.summaryTimer and AILWindow:IsShown() then
            local timeLeftText, timeLeftColor = GetAccountTimeLeftText()
            AILWindow.summaryTimer:SetText(timeLeftColor .. timeLeftText .. "|r")
        end
    end
end)

-- Initial cleanup and LFG reset check
CleanOldRuns()
CheckLFGReset()

------------------------------------------------------------
-- Slash command: /il
------------------------------------------------------------

SLASH_IL1 = "/il"
SlashCmdList["IL"] = function(msg)
    msg = msg and msg:lower() or ""
    if msg == "resetchar" then
        ResetCharacterData()
        RefreshWindow()
    elseif msg == "resetaccount" or msg == "resetall" then
        ResetAccountData()
        RefreshWindow()
    elseif msg == "resetlfg" then
        -- Optional command to manually reset LFG tracking
        LFG_TRACKING.dailyInstances = {}
        LFG_TRACKING.activeSessions = {}  -- Also clear active sessions
        LFG_TRACKING.lastResetCheckDate = nil
        DEFAULT_CHAT_FRAME:AddMessage("AIL: LFG tracking reset.")
    else
        ShowWindow()
    end
end