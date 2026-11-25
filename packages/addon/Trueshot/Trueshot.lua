-- Trueshot: reminds the hunter before a pull of what is easy to forget (see Reminders below), and
-- saves the hunter's character sheet (level, ranged attack power, bow speed and damage,
-- crit, hit, stats, buffs, gear, talents, pet) whenever any of it changes, for Trueshot's
-- `sim ingest` to line up with the combat log by time. The combat log lacks these: it logs a
-- player's item level, not level, and an attack power that is not ranged attack power.
--
-- Also records every action bar and pet bar button press (what the button held, the spell it casts,
-- and whether you were in combat), so a fight review can show presses that did nothing and the
-- busiest buttons for keybinds. The combat log only sees spells that went off.
--
-- Also turns combat logging (with advanced logging) on at every login and zone change, since the
-- game turns it off at logout. `/ts autolog off` stops that.
--
-- Saved per login session: the local wall clock at a whole second, the GetTime() at that second, and
-- rows of "key=value;..." with t, milliseconds since that second. Rows are written only when a value
-- differs from the row before. Presses are "t;slot;kind;spell;combat;name" on the same clock. WoW
-- writes SavedVariables at logout or /reload.

-- Sessions kept: at most this many, and none older than MAX_SESSION_DAYS, so SavedVariables stay small.
local MAX_SESSIONS = 60
local MAX_SESSION_DAYS = 30
-- Presses kept per session; hours of play stay well under it.
local MAX_PRESSES = 50000
-- Events that can change the sheet. Ones this client does not know are skipped.
local EVENTS = {
  "UNIT_AURA", "UNIT_INVENTORY_CHANGED", "PLAYER_EQUIPMENT_CHANGED", "PLAYER_LEVEL_UP", "CHARACTER_POINTS_CHANGED",
  "PLAYER_TALENT_UPDATE", "UNIT_RANGED_ATTACK_POWER", "UNIT_ATTACK_POWER", "UNIT_RANGEDDAMAGE", "UNIT_DAMAGE",
  "UNIT_ATTACK_SPEED", "UNIT_STATS", "UNIT_PET", "UNIT_LEVEL", "COMBAT_RATING_UPDATE", "PLAYER_DAMAGE_DONE_MODS",
  "TRAIT_CONFIG_UPDATED", "TRAIT_NODE_CHANGED", "ACTIVE_COMBAT_CONFIG_CHANGED", "PLAYER_REGEN_ENABLED",
}

local frame = CreateFrame("Frame")
local session
local last
-- GetTime() of the first event in a burst, or nil when none waits.
local pendingAt

-- Forever hides some unit values from addons as secret numbers (retail's restrictions), mostly in
-- combat: no arithmetic, comparison or formatting. A sheet that meets one is not saved (a blank
-- would read as 0), so the last whole sheet stays in force until combat ends.
local sawSecret = false
local function secret(x)
  if issecretvalue ~= nil and issecretvalue(x) then
    sawSecret = true
    return true
  end
  return false
end

-- Attack power's base + buffs + debuffs, or nil when any part is secret.
local function sum(base, pos, neg)
  if base == nil or secret(base) or secret(pos) or secret(neg) then return nil end
  return base + (pos or 0) + (neg or 0)
end

local function num(x)
  if x == nil or secret(x) then return "" end
  if x == math.floor(x) then return tostring(x) end
  return string.format("%.3f", x)
end

-- Name lookups that moved to C_Spell and C_Item in later clients.
local function spellName(id)
  if not id then return nil end
  if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
  return (GetSpellInfo(id))
end

local function itemSpell(id)
  if C_Item and C_Item.GetItemSpell then return select(2, C_Item.GetItemSpell(id)) end
  return GetItemSpell and select(2, GetItemSpell(id))
end

local function itemName(id)
  if C_Item and C_Item.GetItemNameByID then return C_Item.GetItemNameByID(id) end
  return (GetItemInfo(id))
end

local function buffIds(unit)
  local ids = {}
  for i = 1, 64 do
    local id
    if C_UnitAuras and C_UnitAuras.GetBuffDataByIndex then
      local aura = C_UnitAuras.GetBuffDataByIndex(unit, i)
      id = aura and aura.spellId
    else
      id = select(10, UnitBuff(unit, i))
    end
    if not id then break end
    ids[#ids + 1] = id
  end
  table.sort(ids)
  return table.concat(ids, ",")
end

-- "slot:id:enchant:suffix" for each worn item.
local function gear()
  local out = {}
  for slot = 1, 19 do
    local link = GetInventoryItemLink("player", slot)
    local id, enchant, suffix
    if link then
      id, enchant, suffix = link:match("item:(%d+):(%d*):[^:]*:[^:]*:[^:]*:[^:]*:([%-%d]*)")
    end
    if id then out[#out + 1] = slot .. ":" .. id .. ":" .. (enchant or "") .. ":" .. (suffix or "") end
  end
  return table.concat(out, ",")
end

-- Forever runs the retail talent system (C_ClassTalents, C_Traits; GetNumTalentTabs is nil):
-- "spellID:rank" for each talent with points in it, sorted by spell. Choice nodes report the
-- chosen entry's spell.
local function traitTalents()
  local configID = C_ClassTalents.GetActiveConfigID and C_ClassTalents.GetActiveConfigID()
  local config = configID and C_Traits.GetConfigInfo(configID)
  if not config or not config.treeIDs then return nil end
  local out = {}
  for _, treeID in ipairs(config.treeIDs) do
    for _, nodeID in ipairs(C_Traits.GetTreeNodes(treeID) or {}) do
      local node = C_Traits.GetNodeInfo(configID, nodeID)
      local rank = node and (node.activeRank or node.currentRank) or 0
      local entryID = node and rank > 0 and ((node.activeEntry and node.activeEntry.entryID) or (node.entryIDs and node.entryIDs[1]))
      local entry = entryID and C_Traits.GetEntryInfo(configID, entryID)
      local def = entry and entry.definitionID and C_Traits.GetDefinitionInfo(entry.definitionID)
      local spell = def and (def.spellID or def.overriddenSpellID)
      if spell then out[#out + 1] = { spell, rank } end
    end
  end
  table.sort(out, function(a, b) return a[1] < b[1] end)
  for i, t in ipairs(out) do out[i] = t[1] .. ":" .. t[2] end
  return table.concat(out, ",")
end

-- Each tree's ranks in talent order, trees split by "/" (the Classic API), else the trait list
-- above. A client with neither leaves it empty.
local function talents()
  if not GetNumTalentTabs and C_ClassTalents and C_Traits then
    local ok, list = pcall(traitTalents)
    return ok and list or ""
  end
  local trees = {}
  for tab = 1, (GetNumTalentTabs and GetNumTalentTabs() or 0) do
    local ranks = {}
    for i = 1, GetNumTalents(tab) do
      ranks[#ranks + 1] = select(5, GetTalentInfo(tab, i)) or 0
    end
    trees[#trees + 1] = table.concat(ranks)
  end
  return table.concat(trees, "/")
end

local function sheet()
  local v = {}
  local add = function(k, x) v[#v + 1] = k .. "=" .. x end
  add("level", num(UnitLevel("player")))
  add("rap", num(sum(UnitRangedAttackPower("player"))))
  add("ap", num(sum(UnitAttackPower("player"))))
  local speed, low, high, _, _, pct = UnitRangedDamage("player")
  add("rspeed", num(speed))
  add("rmin", num(low))
  add("rmax", num(high))
  add("rpct", num(pct))
  add("rcrit", num(GetRangedCritChance()))
  add("mcrit", num(GetCritChance()))
  add("hit", num(GetHitModifier and GetHitModifier() or 0))
  for i, name in ipairs({ "str", "agi", "sta", "int", "spi" }) do
    add(name, num(select(2, UnitStat("player", i))))
  end
  add("armor", num(select(2, UnitArmor("player"))))
  add("buffs", buffIds("player"))
  add("gear", gear())
  add("talents", talents())
  if UnitExists("pet") then
    add("pet", UnitCreatureFamily("pet") or "")
    add("petlevel", num(UnitLevel("pet")))
    add("petap", num(sum(UnitAttackPower("pet"))))
    add("petspeed", num(UnitAttackSpeed("pet")))
    low, high = UnitDamage("pet")
    add("petmin", num(low))
    add("petmax", num(high))
    add("petbuffs", buffIds("pet"))
  end
  return table.concat(v, ";")
end

-- The bow's speed as last read out of combat (it is secret in combat), for the after-fight summary.
-- Not read while Quick Shots or Rapid Fire hastes it, or every normal shot after would look late.
local bowSpeed
local HASTE_AURAS = { 6150, 3045 }

local function hasted()
  if not (C_UnitAuras and C_UnitAuras.GetPlayerAuraBySpellID) then return false end
  for _, id in ipairs(HASTE_AURAS) do
    if C_UnitAuras.GetPlayerAuraBySpellID(id) then return true end
  end
  return false
end

local function flush()
  local at = pendingAt or GetTime()
  pendingAt = nil
  local ok, speed = pcall(UnitRangedDamage, "player")
  if ok and speed ~= nil and not (issecretvalue ~= nil and issecretvalue(speed)) and speed > 0 and not hasted() then bowSpeed = speed end
  if not session then return end
  -- A value this client guards in a new way must not stop the recorder.
  sawSecret = false
  local ok, row = pcall(sheet)
  if not ok or sawSecret or row == last then return end
  last = row
  session.rows[#session.rows + 1] = "t=" .. math.floor((at - session.gt) * 1000 + 0.5) .. ";" .. row
end

local function press(slot, kind, spell, name)
  if not session or #session.presses >= MAX_PRESSES then return end
  local combat = UnitAffectingCombat("player") and 1 or 0
  session.presses[#session.presses + 1] = math.floor((GetTime() - session.gt) * 1000 + 0.5) .. ";" .. slot .. ";" .. kind
    .. ";" .. (spell or 0) .. ";" .. combat .. ";" .. (name or "")
end

-- Every action button press goes through UseAction, keybinds and clicks alike, whatever bar addon
-- draws the button.
local function onUseAction(slot)
  local kind, id = GetActionInfo(slot)
  if not kind then return end
  local spell, name
  if kind == "spell" and (not id or id == 0) then
    -- A pet bar action (Attack, Follow, a pet ability) dragged to the main bar reports spell 0:
    -- find it on the pet bar by its icon.
    -- Action textures come back as file IDs, pet bar ones as paths or global tokens.
    local function fileID(t)
      if type(t) == "string" and GetFileIDFromPath then return GetFileIDFromPath(t) or t end
      return t
    end
    local icon = fileID(GetActionTexture(slot))
    for i = 1, NUM_PET_ACTION_SLOTS or 10 do
      local petName, petIcon, isToken, _, _, _, petSpell = GetPetActionInfo(i)
      if petName and icon and fileID(isToken and _G[petIcon] or petIcon) == icon then
        if isToken then petName = _G[petName] or petName end
        press(slot, "pet", type(petSpell) == "number" and petSpell or nil, petName)
        return
      end
    end
    name = "Pet action"
  elseif kind == "spell" then
    spell = id
    name = spellName(id)
  elseif kind == "macro" then
    name = GetMacroInfo(id)
    spell = GetMacroSpell and GetMacroSpell(id)
  elseif kind == "item" then
    spell = itemSpell(id)
    name = itemName(id)
  end
  press(slot, kind, spell, name or GetActionText(slot) or (kind .. " " .. tostring(id)))
end

-- Pet bar buttons: Attack, Follow, Stay and the pet's abilities.
local function onPetAction(index)
  local name, _, isToken, _, _, _, spell = GetPetActionInfo(index)
  if not name then return end
  if isToken then name = _G[name] or name end
  press(index, "pet", type(spell) == "number" and spell or nil, name)
end

local function changed()
  if pendingAt then return end
  pendingAt = GetTime()
  -- One read per burst of events (a buff and its stat events land together).
  C_Timer.After(0.05, flush)
end

-- Anchor the session at the moment the wall clock ticks over a second, so rows convert to the
-- combat log's millisecond timestamps.
local function startSession()
  local db = TrueshotDB
  local second = time()
  local ticker
  ticker = C_Timer.NewTicker(0.001, function()
    if time() == second then return end
    ticker:Cancel()
    session = {
      wall = date("%m/%d/%Y %H:%M:%S"),
      started = second + 1,
      gt = GetTime(),
      guid = UnitGUID("player"),
      name = UnitName("player"),
      realm = GetRealmName(),
      rows = {},
      presses = {},
    }
    db.sessions[#db.sessions + 1] = session
    -- Sessions saved before `started` existed age out by count alone.
    local oldest = time() - MAX_SESSION_DAYS * 86400
    while #db.sessions > 1 and (#db.sessions > MAX_SESSIONS or (db.sessions[1].started or oldest) < oldest) do
      table.remove(db.sessions, 1)
    end
    flush()
  end)
end

local function autolog()
  if not TrueshotDB.autolog then return end
  if GetCVar("advancedCombatLogging") ~= "1" then SetCVar("advancedCombatLogging", "1") end
  if not LoggingCombat() then
    LoggingCombat(true)
    print("|cffabd473Trueshot|r: combat logging on")
  end
end

frame:SetScript("OnEvent", function(_, event, unit)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    TrueshotDB.sessions = TrueshotDB.sessions or {}
    if TrueshotDB.autolog == nil then TrueshotDB.autolog = true end
    if select(2, UnitClass("player")) ~= "HUNTER" then return end
    for _, e in ipairs(EVENTS) do pcall(frame.RegisterEvent, frame, e) end
    -- Press tracking must never throw into the player's button press.
    hooksecurefunc("UseAction", function(...) pcall(onUseAction, ...) end)
    if CastPetAction then hooksecurefunc("CastPetAction", function(...) pcall(onPetAction, ...) end) end
    startSession()
    -- Talent changes fire no event this addon receives on Forever (2026-11-06: spent points showed
    -- up only with the next unrelated event), so look every 10 sec; an unchanged sheet is not saved.
    if C_Timer.NewTicker then C_Timer.NewTicker(10, changed) end
  elseif event == "PLAYER_ENTERING_WORLD" then
    autolog()
    changed()
  elseif unit == nil or unit == "player" or unit == "pet" then
    changed()
  end
end)
frame:RegisterEvent("PLAYER_LOGIN")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")

-- Reminders ==================================================================
-- Before a pull: when you target something hostile out of combat, Trueshot checks what is easy to
-- forget and shows one short line in the middle of the screen. Only plain values out of combat are
-- read, so Forever's secret values never get in the way. `/ts remind off` turns it off.

local REMIND_EVERY = 30 -- seconds before the same reminder shows again
local LOW_AMMO = 200
local CALL_PET = 883
local HAWK_ASPECT = 13165

local remindFrame = CreateFrame("Frame", nil, UIParent)
remindFrame:SetSize(600, 60)
remindFrame:SetPoint("TOP", UIParent, "TOP", 0, -180)
remindFrame:Hide()
local remindText = remindFrame:CreateFontString(nil, "OVERLAY")
remindText:SetFont(STANDARD_TEXT_FONT, 20, "OUTLINE")
remindText:SetPoint("CENTER")
remindText:SetTextColor(0.67, 0.83, 0.45)
local remindHide
local lastShown = {}

local function plain(x)
  return x ~= nil and not (issecretvalue ~= nil and issecretvalue(x))
end

local function knows(id)
  if IsPlayerSpell then return IsPlayerSpell(id) end
  return IsSpellKnown and IsSpellKnown(id)
end

-- The names of the player's buffs, or nil when they cannot be read.
local function buffNames()
  local names = {}
  for i = 1, 40 do
    local name
    if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
      local a = C_UnitAuras.GetAuraDataByIndex("player", i, "HELPFUL")
      name = a and a.name
    elseif UnitBuff then
      name = UnitBuff("player", i)
    end
    if name == nil then break end
    if not plain(name) then return nil end
    names[#names + 1] = name
  end
  return names
end

-- What to remind about right now, most important first.
local function reminders()
  local out = {}
  if knows(CALL_PET) then
    if not UnitExists("pet") then
      out[#out + 1] = "no pet out"
    elseif UnitIsDead("pet") then
      out[#out + 1] = "pet is dead"
    elseif GetPetHappiness then
      local happiness = GetPetHappiness()
      if plain(happiness) and happiness == 1 then out[#out + 1] = "pet is unhappy, feed it" end
    end
  end
  local names = buffNames()
  if names and knows(HAWK_ASPECT) then
    local aspect
    for _, n in ipairs(names) do
      if n:find("^Aspect of the") then aspect = n end
    end
    if not aspect then
      out[#out + 1] = "no Aspect"
    elseif aspect:find("Cheetah") or aspect:find("Pack") then
      out[#out + 1] = aspect .. " is on"
    end
  end
  -- No mana reminder: the player's mana is a secret value even out of combat (2026-11-07).
  local ok, ammo = pcall(GetInventoryItemCount, "player", 0)
  if ok and plain(ammo) and GetInventoryItemID("player", 0) and ammo < LOW_AMMO then
    out[#out + 1] = string.format("%d arrows left", ammo)
  end
  return out
end

local function remind()
  if not TrueshotDB.remind or InCombatLockdown() then return end
  if not UnitExists("target") or not UnitCanAttack("player", "target") or UnitIsDead("target") then return end
  local now = GetTime()
  local fresh = {}
  for _, r in ipairs(reminders()) do
    if not lastShown[r] or now - lastShown[r] > REMIND_EVERY then
      fresh[#fresh + 1] = r
      lastShown[r] = now
    end
  end
  if #fresh == 0 then return end
  remindText:SetText(table.concat(fresh, "   /   "))
  remindFrame:Show()
  if remindHide then remindHide:Cancel() end
  remindHide = C_Timer.NewTimer(4, function() remindFrame:Hide() end)
end

local remindEvents = CreateFrame("Frame")
remindEvents:SetScript("OnEvent", function(_, event)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    if TrueshotDB.remind == nil then TrueshotDB.remind = true end
    if select(2, UnitClass("player")) == "HUNTER" then remindEvents:RegisterEvent("PLAYER_TARGET_CHANGED") end
  elseif event == "PLAYER_TARGET_CHANGED" then
    pcall(remind)
  end
end)
remindEvents:RegisterEvent("PLAYER_LOGIN")
TrueshotReminders = reminders

-- After-fight summary ========================================================
-- What Forever lets an addon read (tested in game 2026-11-07): your own casts (UNIT_SPELLCAST_*
-- spell ids) and GetTime() stay plain in combat. Registering COMBAT_LOG_EVENT_UNFILTERED is a
-- protected action ("blocked from an action only available to the Blizzard UI", no Lua error). The
-- bow's speed, pet and target health are secret in combat; the player's mana is secret even out of
-- combat. So damage never reaches an addon. So at
-- the end of a fight Trueshot prints one line from timing alone: Auto Shots fired against what the
-- bow allowed, the late ones and the time they cost, and your casts. Haste it cannot see (Quick
-- Shots, the quiver) makes shots look early, never late, so "late" stays honest; Rapid Fire's 40% is
-- counted. Each summary is also saved, so `sim review` can check it against the log.
-- `/ts summary off` turns it off.

local AUTO_SHOT = 75
local RAPID_FIRE = 3045
local RAPID_FIRE_SEC = 15
local RAPID_FIRE_HASTE = 1.4
local LATE_SLACK = 0.3   -- seconds over the bow's speed before a shot counts as late
local STOPPED = 5        -- a gap longer than this is a stop (moving, out of range), not a late shot
local MIN_FIGHT = 8      -- seconds; shorter fights get no summary

local fight

local function fightStart()
  fight = { start = GetTime(), shots = {}, casts = {}, rapid = {}, speed = bowSpeed }
end

local function fightCast(spellID)
  if not fight or not spellID then return end
  local now = GetTime()
  if spellID == AUTO_SHOT then
    fight.shots[#fight.shots + 1] = now
    return
  end
  if spellID == RAPID_FIRE then fight.rapid[#fight.rapid + 1] = now end
  local name = spellName(spellID) or tostring(spellID)
  fight.casts[name] = (fight.casts[name] or 0) + 1
end

-- The bow's speed at a moment, with Rapid Fire's haste when it was up.
local function speedAt(f, t)
  for _, r in ipairs(f.rapid) do
    if t >= r and t <= r + RAPID_FIRE_SEC then return f.speed / RAPID_FIRE_HASTE end
  end
  return f.speed
end

-- The summary of a finished fight, or nil when there is nothing worth saying.
local function summarize(f, now)
  local length = now - f.start
  if length < MIN_FIGHT then return nil end
  local n = #f.shots
  local parts = {}
  local saved = { start = f.start, length = length, shots = n }
  if n >= 2 and f.speed then
    local late, lost, stops, stopped = 0, 0, 0, 0
    -- Shots the bow allowed between the first and the last, from the time each gap could hold.
    local possible = 1
    for i = 2, n do
      local gap = f.shots[i] - f.shots[i - 1]
      local speed = speedAt(f, f.shots[i - 1])
      possible = possible + math.max(1, math.floor(gap / speed + 0.25))
      if gap > STOPPED then
        stops = stops + 1
        stopped = stopped + gap
      elseif gap > speed + LATE_SLACK then
        late = late + 1
        lost = lost + gap - speed
      end
    end
    parts[#parts + 1] = string.format("Auto Shot %d of %d", n, possible)
    if late > 0 then parts[#parts + 1] = string.format("%d late (%.1f sec lost)", late, lost) end
    if stops > 0 then parts[#parts + 1] = string.format("stopped %d %s (%.0f sec)", stops, stops == 1 and "time" or "times", stopped) end
    saved.possible, saved.late, saved.lost, saved.stops = possible, late, lost, stops
  elseif n >= 2 then
    parts[#parts + 1] = string.format("Auto Shot %d (bow speed unknown)", n)
  end
  local casts = {}
  for name, c in pairs(f.casts) do casts[#casts + 1] = { name, c } end
  table.sort(casts, function(a, b) return a[2] > b[2] end)
  local list = {}
  for i = 1, math.min(5, #casts) do list[i] = casts[i][1] .. " " .. casts[i][2] end
  if #list > 0 then parts[#parts + 1] = table.concat(list, ", ") end
  if #parts == 0 then return nil end
  return string.format("%.0f sec: %s", length, table.concat(parts, "; ")), saved
end

local summaryEvents = CreateFrame("Frame")
summaryEvents:SetScript("OnEvent", function(_, event, unit, _, spellID)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    if TrueshotDB.summary == nil then TrueshotDB.summary = true end
    if select(2, UnitClass("player")) ~= "HUNTER" then return end
    for _, e in ipairs({ "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "UNIT_SPELLCAST_SUCCEEDED" }) do summaryEvents:RegisterEvent(e) end
  elseif event == "PLAYER_REGEN_DISABLED" then
    pcall(fightStart)
  elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
    if unit == "player" then pcall(fightCast, spellID) end
  elseif event == "PLAYER_REGEN_ENABLED" then
    local f = fight
    fight = nil
    if not f or not TrueshotDB.summary then return end
    local ok, line, saved = pcall(summarize, f, GetTime())
    if not ok or not line then return end
    print("|cffabd473Trueshot|r: " .. line)
    if session then
      session.fights = session.fights or {}
      saved.t = math.floor((saved.start - session.gt) * 1000 + 0.5)
      saved.start = nil
      session.fights[#session.fights + 1] = saved
    end
  end
end)
summaryEvents:RegisterEvent("PLAYER_LOGIN")
TrueshotSummarize = summarize

-- Card look =================================================================
-- The boss card and the settings window share one look: a dark panel with a coloured border, all
-- text 16 px or larger. A client without BackdropTemplate gets the panel without the border.

local TS_GREEN = { 0.67, 0.83, 0.45 }
local TS_RED = { 1, 0.3, 0.2 }
local TS_GOLD = { 1, 0.82, 0 }
local TS_GREY = { 0.78, 0.78, 0.78 }
local BACKDROP = BackdropTemplateMixin and "BackdropTemplate" or nil

local function text(parent, size, color, flags)
  local fs = parent:CreateFontString(nil, "OVERLAY")
  fs:SetFont(STANDARD_TEXT_FONT, size, flags or "")
  fs:SetTextColor(unpack(color or { 1, 1, 1 }))
  fs:SetJustifyH("LEFT")
  return fs
end

local function cardBackdrop(f)
  if f.SetBackdrop then
    f:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 2 })
    f:SetBackdropColor(0.06, 0.06, 0.08, 0.92)
  else
    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.06, 0.06, 0.08, 0.92)
  end
end

local function cardBorder(f, color)
  if f.SetBackdropBorderColor then f:SetBackdropBorderColor(unpack(color)) end
end

-- A frame's position as saved in TrueshotDB[key], and back.
local function savePos(f, key)
  local point, _, relPoint, x, y = f:GetPoint()
  TrueshotDB[key] = { point, relPoint, x, y }
end

local function loadPos(f, key)
  local p = TrueshotDB[key]
  if type(p) ~= "table" then return end
  f:ClearAllPoints()
  f:SetPoint(p[1], UIParent, p[2], p[3], p[4])
end

local function spellIcon(id)
  if C_Spell and C_Spell.GetSpellTexture then return C_Spell.GetSpellTexture(id) end
  return GetSpellTexture and GetSpellTexture(id)
end

-- Boss alert =================================================================
-- Dungeon bosses look like any other elite, but the game fires ENCOUNTER_START when a boss is pulled
-- (every boss in the Razorfen Downs runs of 2026-11-21 did, rares included). Trueshot then shows a
-- card near the top of the screen: the boss's name and a row per cooldown (Rapid Fire, Berserking)
-- with "Ready" or the time left, counting down while the card is up, and plays the raid warning
-- sound. If both were ready and neither has gone off a few seconds in (a press during an Aimed Shot
-- cast fails with "Another action is in progress"), the card comes back with a red border and the
-- sound again. The card can be dragged elsewhere from the settings window ("Move boss alert").
-- `/ts boss off` turns it off, `/ts boss test` shows it.

local COOLDOWNS = {
  { id = 3045, name = "Rapid Fire", sec = 300 },
  { id = 20554, name = "Berserking", sec = 180 },
}
local NUDGE_AFTER = 4 -- seconds into the pull before "still ready"
local ALERT_SEC = 6
local ROW_H = 40
local TOP_H = 56

local bossFrame = CreateFrame("Frame", "TrueshotBossCard", UIParent, BACKDROP)
bossFrame:SetSize(360, TOP_H + 12)
bossFrame:SetPoint("TOP", UIParent, "TOP", 0, -120)
bossFrame:SetFrameStrata("HIGH")
bossFrame:SetClampedToScreen(true)
bossFrame:SetMovable(true)
bossFrame:EnableMouse(false)
bossFrame:Hide()
cardBackdrop(bossFrame)
cardBorder(bossFrame, TS_GREEN)
local bossTitle = text(bossFrame, 26, TS_GOLD)
bossTitle:SetPoint("TOPLEFT", 18, -16)
bossTitle:SetPoint("RIGHT", -18, 0)
local bossNote = text(bossFrame, 16, TS_GREY)
bossNote:SetPoint("TOPLEFT", 18, -TOP_H)
bossNote:SetPoint("RIGHT", -18, 0)

local bossRows = {}
local function bossRow(i)
  if bossRows[i] then return bossRows[i] end
  local y = -TOP_H - (i - 1) * ROW_H
  local icon = bossFrame:CreateTexture(nil, "ARTWORK")
  icon:SetSize(32, 32)
  icon:SetPoint("TOPLEFT", 18, y)
  local name = text(bossFrame, 20, { 1, 1, 1 })
  name:SetPoint("LEFT", icon, "RIGHT", 12, 0)
  local status = text(bossFrame, 20, TS_GREEN)
  status:SetJustifyH("RIGHT")
  status:SetPoint("RIGHT", bossFrame, "RIGHT", -18, 0)
  status:SetPoint("TOP", icon, "TOP", 0, -6)
  bossRows[i] = { icon = icon, name = name, status = status }
  return bossRows[i]
end

local bossHide
local moving = false
-- GetTime() of each cooldown's last cast this login, the fallback when the cooldown API is secret.
local lastCast = {}
local encounter

-- Seconds until the spell is ready (0 when ready), from the cooldown API when it gives plain
-- numbers, else from the last cast seen this login.
local function cooldownLeft(cd)
  local now = GetTime()
  local start, duration
  if C_Spell and C_Spell.GetSpellCooldown then
    local ok, info = pcall(C_Spell.GetSpellCooldown, cd.id)
    if ok and info then start, duration = info.startTime, info.duration end
  elseif GetSpellCooldown then
    local ok, s, d = pcall(GetSpellCooldown, cd.id)
    if ok then start, duration = s, d end
  end
  if plain(start) and plain(duration) then
    -- A global cooldown from another spell shows as 1.5 sec or less: still ready.
    if start == 0 or duration <= 1.5 then return 0 end
    return math.max(0, start + duration - now)
  end
  local t = lastCast[cd.id]
  return t and math.max(0, t + cd.sec - now) or 0
end

-- The cooldowns the player knows, each with its seconds left.
local function cooldowns()
  local out = {}
  for _, cd in ipairs(COOLDOWNS) do
    if knows(cd.id) then out[#out + 1] = { cd = cd, left = cooldownLeft(cd) } end
  end
  return out
end

-- Fills the card's rows from the cooldowns as they are now and sizes the card to fit.
local function renderBoss()
  local list = cooldowns()
  for i, c in ipairs(list) do
    local row = bossRow(i)
    row.icon:SetTexture(spellIcon(c.cd.id))
    row.name:SetText(c.cd.name)
    if c.left < 1 then
      row.status:SetText("Ready")
      row.status:SetTextColor(unpack(TS_GREEN))
    else
      row.status:SetText(string.format("%d:%02d", math.floor(c.left / 60), math.floor(c.left % 60)))
      row.status:SetTextColor(unpack(TS_GREY))
    end
    row.icon:Show(); row.name:Show(); row.status:Show()
  end
  for i = #list + 1, #bossRows do
    local row = bossRows[i]
    row.icon:Hide(); row.name:Hide(); row.status:Hide()
  end
  local note = ""
  if moving then
    note = "Drag the card, then press Done moving."
  elseif #list == 0 then
    note = "No cooldowns learned yet."
  end
  bossNote:SetText(note)
  local h = TOP_H + #list * ROW_H + 8
  if note ~= "" then
    bossNote:ClearAllPoints()
    bossNote:SetPoint("TOPLEFT", 18, -h)
    bossNote:SetPoint("RIGHT", -18, 0)
    h = h + 30
  end
  bossFrame:SetHeight(h)
end

local bossElapsed = 0
bossFrame:SetScript("OnUpdate", function(_, elapsed)
  bossElapsed = bossElapsed + elapsed
  if bossElapsed < 0.2 then return end
  bossElapsed = 0
  pcall(renderBoss)
end)

local fadeIn = bossFrame:CreateAnimationGroup()
local fadeInAlpha = fadeIn:CreateAnimation("Alpha")
fadeInAlpha:SetFromAlpha(0)
fadeInAlpha:SetToAlpha(1)
fadeInAlpha:SetDuration(0.15)
local fadeOut = bossFrame:CreateAnimationGroup()
local fadeOutAlpha = fadeOut:CreateAnimation("Alpha")
fadeOutAlpha:SetFromAlpha(1)
fadeOutAlpha:SetToAlpha(0)
fadeOutAlpha:SetDuration(0.6)
fadeOut:SetScript("OnFinished", function() bossFrame:Hide() end)

local function bossSound()
  if not TrueshotDB.bossSound then return end
  pcall(PlaySound, SOUNDKIT and SOUNDKIT.RAID_WARNING or 8959, "Master")
end

local function showBoss(title, urgent)
  if moving then return end
  bossTitle:SetText(title)
  cardBorder(bossFrame, urgent and TS_RED or TS_GREEN)
  renderBoss()
  fadeOut:Stop()
  if not bossFrame:IsShown() then
    bossFrame:Show()
    fadeIn:Play()
  end
  bossSound()
  if bossHide then bossHide:Cancel() end
  bossHide = C_Timer.NewTimer(ALERT_SEC, function() fadeOut:Play() end)
end

local function bossStart(name)
  local list = cooldowns()
  local id = { start = GetTime() }
  encounter = id
  local readyAtPull = {}
  for _, c in ipairs(list) do
    if c.left < 1 then readyAtPull[#readyAtPull + 1] = c.cd end
  end
  showBoss(name or "Boss", false)
  if #readyAtPull == 0 then return end
  C_Timer.After(NUDGE_AFTER, function()
    if encounter ~= id then return end
    local still = 0
    for _, cd in ipairs(readyAtPull) do
      if not lastCast[cd.id] or lastCast[cd.id] < id.start then still = still + 1 end
    end
    if still == #readyAtPull then showBoss("Use your cooldowns!", true) end
  end)
end

-- Move mode: the card stays up and can be dragged; its spot is saved in TrueshotDB.bossPos.
local function setBossMoving(on)
  moving = on
  if bossHide then bossHide:Cancel() end
  fadeOut:Stop()
  fadeIn:Stop()
  bossFrame:EnableMouse(on)
  if on then
    bossTitle:SetText("Boss alert")
    cardBorder(bossFrame, { 1, 1, 1 })
    renderBoss()
    bossFrame:SetAlpha(1)
    bossFrame:Show()
  else
    bossFrame:Hide()
  end
end
bossFrame:RegisterForDrag("LeftButton")
bossFrame:SetScript("OnDragStart", function(self) if moving then self:StartMoving() end end)
bossFrame:SetScript("OnDragStop", function(self)
  self:StopMovingOrSizing()
  savePos(self, "bossPos")
end)

local bossEvents = CreateFrame("Frame")
bossEvents:SetScript("OnEvent", function(_, event, a, b, c)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    if TrueshotDB.boss == nil then TrueshotDB.boss = true end
    if TrueshotDB.bossSound == nil then TrueshotDB.bossSound = true end
    loadPos(bossFrame, "bossPos")
    if select(2, UnitClass("player")) ~= "HUNTER" then return end
    for _, e in ipairs({ "ENCOUNTER_START", "ENCOUNTER_END", "UNIT_SPELLCAST_SUCCEEDED" }) do pcall(bossEvents.RegisterEvent, bossEvents, e) end
  elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
    if a == "player" then
      for _, cd in ipairs(COOLDOWNS) do
        if c == cd.id then lastCast[cd.id] = GetTime() end
      end
    end
  elseif event == "ENCOUNTER_START" then
    -- encounterID, encounterName, difficultyID, groupSize
    if TrueshotDB.boss then pcall(bossStart, b) end
  elseif event == "ENCOUNTER_END" then
    encounter = nil
  end
end)
bossEvents:RegisterEvent("PLAYER_LOGIN")
TrueshotBossTest = function() bossStart("Test Boss") end

-- Tracking macro =============================================================
-- One button for the right tracking. Trueshot keeps a character macro named "TrueshotTrack" whose
-- /cast follows your target's creature type, rewritten out of combat whenever the target changes
-- (macros cannot be edited in combat, so a pull keeps the last one). `/ts track` makes the macro;
-- drag it to a bar. A target with no tracking of its own (critters, mechanicals) leaves it as it
-- was.

local TRACK_MACRO = "TrueshotTrack"
local TRACKING = {
  Beast = 1494, Humanoid = 19883, Undead = 19884, Demon = 19878,
  Elemental = 19880, Giant = 19882, Dragonkin = 19879,
}

-- The tracking spell for the target, or nil when it has none or the player has not learned it.
local function trackSpell()
  if not UnitExists("target") then return nil end
  local kind = UnitCreatureType("target")
  if not plain(kind) then return nil end
  local id = TRACKING[kind]
  if id and knows(id) then return id end
  return nil
end

local function trackBody(id)
  return "#showtooltip\n/cast " .. spellName(id)
end

local function updateTrack()
  if InCombatLockdown() then return end
  local index = GetMacroIndexByName(TRACK_MACRO)
  local id = trackSpell()
  if index == 0 or not id then return end
  local body = trackBody(id)
  if GetMacroBody(index) ~= body then EditMacro(index, TRACK_MACRO, nil, body) end
end

local function makeTrack()
  if InCombatLockdown() then
    print("|cffabd473Trueshot|r: leave combat first")
    return
  end
  if GetMacroIndexByName(TRACK_MACRO) == 0 then
    local ok, index = pcall(CreateMacro, TRACK_MACRO, "INV_Misc_QuestionMark", trackBody(trackSpell() or TRACKING.Beast), true)
    if not ok or not index or index == 0 then
      print("|cffabd473Trueshot|r: could not make the macro (are your character macro slots full?)")
      return
    end
  end
  updateTrack()
  print("|cffabd473Trueshot|r: macro " .. TRACK_MACRO .. " is ready under character macros; drag it to a bar")
end

-- The name and active flag of minimap tracking entry i, from the table or the multi-value form.
local function trackingEntry(i)
  local a, _, c = C_Minimap.GetTrackingInfo(i)
  if type(a) == "table" then return a.name, a.active end
  return a, c
end

-- Automatic tracking: out of combat, targeting an enemy switches the minimap tracking to its creature
-- type through C_Minimap.SetTracking, with no keypress (tested in game 2026-11-25: the call is not
-- blocked, and hunter tracking sits in the minimap list beside the town services). Not in combat: a Track spell is a cast, and switching on every
-- target change mid-fight could cost shots. The macro above covers combat. `/ts autotrack off`
-- turns it off.
local function autoTrack()
  if not TrueshotDB.autotrack or InCombatLockdown() then return end
  if not (C_Minimap and C_Minimap.GetNumTrackingTypes and C_Minimap.SetTracking) then return end
  if not UnitExists("target") or not UnitCanAttack("player", "target") or UnitIsDead("target") then return end
  local id = trackSpell()
  if not id then return end
  local want = spellName(id)
  local count = C_Minimap.GetNumTrackingTypes()
  if not plain(count) then return end
  for i = 1, count do
    local ok, name, active = pcall(trackingEntry, i)
    if ok and plain(name) and name == want then
      if not active then C_Minimap.SetTracking(i, true) end
      return
    end
  end
end

local trackEvents = CreateFrame("Frame")
trackEvents:SetScript("OnEvent", function(_, event)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    if TrueshotDB.autotrack == nil then TrueshotDB.autotrack = true end
    if select(2, UnitClass("player")) ~= "HUNTER" then return end
    trackEvents:RegisterEvent("PLAYER_TARGET_CHANGED")
    trackEvents:RegisterEvent("PLAYER_REGEN_ENABLED")
  else
    pcall(updateTrack)
    pcall(autoTrack)
  end
end)
trackEvents:RegisterEvent("PLAYER_LOGIN")

-- Sting timer ================================================================
-- Seconds left on each of your Serpent Stings, under the middle of the screen: the target's on top,
-- larger, with "no sting" in combat when it has none, and every other stung mob below it by name,
-- soonest to run out first. Red at 4 sec or less, so you know when to recast. Forever does not let an
-- addon read the target's debuffs in combat ("Auras cannot be accessed when secret while tainted",
-- 2026-11-25), so the timers run from your own casts, which stay readable: each Serpent Sting cast
-- starts 15 sec on the mob it was cast at (GUIDs stay plain in combat, so each mob keeps its own,
-- checked in game 2026-11-25). A sting that missed or was resisted still counts, one another hunter
-- put up does not, and a mob that dies keeps its line until the 15 sec are up (deaths are only in the
-- combat log, which addons cannot read). A cast with a hostile mouseover is taken to be at the
-- mouseover, as the sting macro sends it. `/ts sting off` turns it off.

local SERPENT_STING = 1978
local STING_SEC = 15
local STING_RED = 4
local STING_ROWS = 6 -- other mobs listed below the target at most
local STING_GREEN = { 0.67, 0.83, 0.45 }
local STING_WARN = { 1, 0.3, 0.2 }

local stingFrame = CreateFrame("Frame", nil, UIParent)
stingFrame:SetSize(300, 30)
stingFrame:SetPoint("TOP", UIParent, "CENTER", 0, -120)
stingFrame:Hide()
local stingText = stingFrame:CreateFontString(nil, "OVERLAY")
stingText:SetFont(STANDARD_TEXT_FONT, 22, "OUTLINE")
stingText:SetPoint("TOP")
local stingRows = {}
for i = 1, STING_ROWS do
  local fs = stingFrame:CreateFontString(nil, "OVERLAY")
  fs:SetFont(STANDARD_TEXT_FONT, 18, "OUTLINE")
  fs:SetPoint("TOP", stingText, "BOTTOM", 0, -4 - (i - 1) * 22)
  stingRows[i] = fs
end

-- A unit's GUID when the client gives it plainly, else nil (then every mob shares one timer).
local function unitGuid(unit)
  local ok, guid = pcall(UnitGUID, unit)
  if ok and plain(guid) then return guid end
  return nil
end

-- Each stung mob by GUID ("any" when GUIDs are hidden): when it was stung and its name.
local stung = {}

local function left(s)
  return math.max(0, s.at + STING_SEC - GetTime())
end

local stingElapsed = 0
local function stingTick(_, elapsed)
  stingElapsed = stingElapsed + elapsed
  if stingElapsed < 0.1 then return end
  stingElapsed = 0
  -- The target's line.
  local hostile = UnitExists("target") and UnitCanAttack("player", "target") and not UnitIsDead("target")
  local target = hostile and (unitGuid("target") or "any") or nil
  local mine = target and stung[target]
  if not hostile then
    stingText:SetText("")
  elseif not mine or left(mine) == 0 then
    stingText:SetTextColor(unpack(STING_WARN))
    stingText:SetText(InCombatLockdown() and "no sting" or "")
  else
    local l = left(mine)
    stingText:SetTextColor(unpack(l <= STING_RED and STING_WARN or STING_GREEN))
    stingText:SetText(string.format("Sting %d", math.ceil(l)))
  end
  -- Every other mob with a sting still running, soonest out first.
  local others = {}
  for guid, s in pairs(stung) do
    if left(s) == 0 then
      stung[guid] = nil
    elseif guid ~= target then
      others[#others + 1] = s
    end
  end
  table.sort(others, function(a, b) return a.at < b.at end)
  for i, fs in ipairs(stingRows) do
    local s = others[i]
    if s then
      local l = left(s)
      fs:SetTextColor(unpack(l <= STING_RED and STING_WARN or { 0.85, 0.85, 0.85 }))
      fs:SetText(string.format("%s %d", s.name, math.ceil(l)))
    else
      fs:SetText("")
    end
  end
end

local stingEvents = CreateFrame("Frame")
stingEvents:SetScript("OnEvent", function(_, event, unit, _, spellID)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    TrueshotDB.stingRead = nil
    if TrueshotDB.sting == nil then TrueshotDB.sting = true end
    if select(2, UnitClass("player")) ~= "HUNTER" then return end
    stingEvents:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
    stingFrame:SetScript("OnUpdate", stingTick)
    if TrueshotDB.sting then stingFrame:Show() end
  elseif unit == "player" and plain(spellID) and spellName(spellID) == spellName(SERPENT_STING) then
    -- The sting macro sends it at a hostile mouseover first, else at the target.
    local at = UnitExists("mouseover") and UnitCanAttack("player", "mouseover") and not UnitIsDead("mouseover") and "mouseover" or "target"
    local ok, name = pcall(UnitName, at)
    stung[unitGuid(at) or "any"] = { at = GetTime(), name = (ok and plain(name) and name) or "Sting" }
  end
end)
stingEvents:RegisterEvent("PLAYER_LOGIN")

-- Carrot swap ================================================================
-- Carrot on a Stick only speeds up the mount, so it wastes a trinket slot in a fight. Mounting puts
-- it in slot 14 and remembers the trinket it replaced (TrueshotDB.carrotBack); dismounting puts that
-- trinket back. Equipping is not allowed in combat, so a dismount in combat (dazed off the mount)
-- swaps when combat ends. To start, wear your fight trinket in slot 14 and keep the Carrot in your
-- bags. `/ts carrot off` turns it off.

local CARROT = 11122
local CARROT_SLOT = 14
local carrotPending = false

local function bagCount(id)
  if C_Item and C_Item.GetItemCount then return C_Item.GetItemCount(id) end
  return GetItemCount and GetItemCount(id) or 0
end

-- Moved to C_Item in the retail-based client Forever runs.
local function equip(id, slot)
  if C_Item and C_Item.EquipItemByName then return C_Item.EquipItemByName(id, slot) end
  return EquipItemByName(id, slot)
end

local function carrotSwap()
  if not TrueshotDB.carrot then return end
  if InCombatLockdown() then
    carrotPending = true
    return
  end
  carrotPending = false
  local worn = GetInventoryItemID("player", CARROT_SLOT)
  if IsMounted() then
    if worn == CARROT or bagCount(CARROT) == 0 then return end
    -- Remembered only when it is a trinket that is not the Carrot.
    if worn then TrueshotDB.carrotBack = worn end
    equip(CARROT, CARROT_SLOT)
  elseif worn == CARROT then
    local back = TrueshotDB.carrotBack
    if not back then
      if not TrueshotDB.carrotTold then
        print("|cffabd473Trueshot|r: carrot swap: equip your fight trinket in slot 14 once; from then on the Carrot goes on when you mount and comes off when you land")
        TrueshotDB.carrotTold = true
      end
      return
    end
    if GetInventoryItemID("player", 13) == back then return end
    equip(back, CARROT_SLOT)
  end
end

local carrotError
local function tryCarrot()
  local ok, err = pcall(carrotSwap)
  if not ok then carrotError = tostring(err) end
end

-- What the swap sees, for `/ts carrot test`.
local function carrotTest()
  local ok, mounted = pcall(IsMounted)
  print(string.format("|cffabd473Trueshot|r carrot: setting %s, mounted %s, in combat %s, slot 13 %s, slot 14 %s, Carrot in bags %s, fight trinket %s, last error %s",
    tostring(TrueshotDB.carrot), ok and tostring(mounted) or ("error " .. tostring(mounted)), tostring(InCombatLockdown()),
    tostring(GetInventoryItemID("player", 13)), tostring(GetInventoryItemID("player", CARROT_SLOT)), tostring(bagCount(CARROT)),
    tostring(TrueshotDB.carrotBack), carrotError or "none"))
  tryCarrot()
end

local carrotEvents = CreateFrame("Frame")
carrotEvents:SetScript("OnEvent", function(_, event, unit)
  if event == "PLAYER_LOGIN" then
    TrueshotDB = TrueshotDB or {}
    if TrueshotDB.carrot == nil then TrueshotDB.carrot = true end
    for _, e in ipairs({ "PLAYER_MOUNT_DISPLAY_CHANGED", "UNIT_AURA", "PLAYER_REGEN_ENABLED" }) do pcall(carrotEvents.RegisterEvent, carrotEvents, e) end
  elseif event == "UNIT_AURA" and unit ~= "player" then
    return
  elseif event == "PLAYER_REGEN_ENABLED" and not carrotPending then
    return
  else
    tryCarrot()
  end
end)
carrotEvents:RegisterEvent("PLAYER_LOGIN")

-- Settings window ============================================================
-- `/ts` on its own opens a window with every option as a checkbox and the one-off actions as
-- buttons, so the chat commands need not be remembered (they all still work). Drag it by any empty
-- part; Escape or the X closes it. Its spot is saved in TrueshotDB.windowPos.

local PREFIX = "|cffabd473Trueshot|r: "
local WIN_W = 580

local buttonFont = CreateFont("TrueshotButtonFont")
buttonFont:SetFont(STANDARD_TEXT_FONT, 16, "")
buttonFont:SetTextColor(1, 0.82, 0)

local function setSting(on)
  TrueshotDB.sting = on
  if on then stingFrame:Show() else stingFrame:Hide() end
end

local function statusLine()
  local db = TrueshotDB
  return string.format("Combat log %s.  This session: %d sheet rows, %d presses.  %d sessions saved.",
    LoggingCombat() and "on" or "OFF", session and #session.rows or 0, session and #session.presses or 0, #(db.sessions or {}))
end

local win, winStatus, moveButton
local winChecks = {}

local function refreshWindow()
  winStatus:SetText(statusLine())
  for _, cb in ipairs(winChecks) do cb:SetChecked(TrueshotDB[cb.key] and true or false) end
  moveButton:SetText(moving and "Done moving" or "Move boss alert")
end

local function buildWindow()
  win = CreateFrame("Frame", "TrueshotWindow", UIParent, BACKDROP)
  win:SetWidth(WIN_W)
  win:SetPoint("CENTER")
  win:SetFrameStrata("DIALOG")
  win:SetClampedToScreen(true)
  win:SetMovable(true)
  win:EnableMouse(true)
  win:RegisterForDrag("LeftButton")
  win:SetScript("OnDragStart", win.StartMoving)
  win:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    savePos(self, "windowPos")
  end)
  cardBackdrop(win)
  cardBorder(win, TS_GREEN)
  loadPos(win, "windowPos")
  tinsert(UISpecialFrames, "TrueshotWindow")

  local close = CreateFrame("Button", nil, win, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -4, -4)

  local title = text(win, 24, TS_GREEN)
  title:SetPoint("TOPLEFT", 20, -18)
  title:SetText("Trueshot")
  winStatus = text(win, 16, TS_GREY)
  winStatus:SetPoint("TOPLEFT", 20, -52)
  winStatus:SetWidth(WIN_W - 40)

  local y = -96
  local function heading(label)
    local h = text(win, 18, TS_GOLD)
    h:SetPoint("TOPLEFT", 20, y)
    h:SetText(label)
    y = y - 32
  end

  local function check(key, label, desc, onChange)
    local cb = CreateFrame("CheckButton", nil, win, "UICheckButtonTemplate")
    cb:SetSize(30, 30)
    cb:SetPoint("TOPLEFT", 16, y + 4)
    -- The template's own label (text or Text, by client) is replaced by the 16 px one below.
    for _, k in ipairs({ "text", "Text" }) do
      if type(cb[k]) == "table" and cb[k].SetText then cb[k]:SetText("") end
    end
    cb.key = key
    local name = text(win, 16, { 1, 1, 1 })
    name:SetPoint("TOPLEFT", 54, y)
    name:SetText(label)
    local d = text(win, 16, TS_GREY)
    d:SetPoint("TOPLEFT", 54, y - 22)
    d:SetWidth(WIN_W - 74)
    d:SetText(desc)
    cb:SetScript("OnClick", function(self)
      local on = self:GetChecked() and true or false
      TrueshotDB[key] = on
      if onChange then onChange(on) end
    end)
    winChecks[#winChecks + 1] = cb
    -- A description that wraps pushes the next row down instead of running into it.
    local dh = d:GetStringHeight()
    y = y - 22 - ((dh and dh > 0) and dh or 20) - 14
  end

  local col = 0
  local function button(label, onClick)
    local b = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
    b:SetSize((WIN_W - 52) / 2, 32)
    b:SetPoint("TOPLEFT", 20 + col * ((WIN_W - 52) / 2 + 12), y)
    b:SetNormalFontObject(buttonFont)
    b:SetHighlightFontObject(buttonFont)
    b:SetDisabledFontObject(buttonFont)
    b:SetText(label)
    b:SetScript("OnClick", function()
      onClick(b)
      refreshWindow()
    end)
    col = col + 1
    if col == 2 then
      col = 0
      y = y - 42
    end
    return b
  end
  local function endButtons()
    if col ~= 0 then
      col = 0
      y = y - 42
    end
    y = y - 10
  end

  heading("Alerts")
  check("remind", "Pre-pull reminders", "Pet, Aspect and ammo, when you target an enemy out of combat.")
  check("boss", "Boss alert", "A card with your cooldowns when a boss is pulled.")
  check("bossSound", "Boss alert sound", "The raid warning sound with the card.")
  check("autotrack", "Automatic tracking", "Out of combat, switch tracking to the type of the enemy you target.")
  check("sting", "Sting timer", "Serpent Sting time left on your target.", setSting)
  check("carrot", "Carrot swap", "Carrot on a Stick in trinket slot 14 while mounted, your fight trinket back when you land.", function() tryCarrot() end)
  check("summary", "Fight summary", "Auto Shot report in chat after each fight.")
  heading("Recording")
  check("autolog", "Combat logging", "Turn the combat log on at every login and zone change.", function(on) if on then autolog() end end)
  y = y - 6
  heading("Actions")
  button("Test boss alert", function() TrueshotBossTest() end)
  moveButton = button("Move boss alert", function() setBossMoving(not moving) end)
  button("Show reminders", function()
    local list = TrueshotReminders()
    print(PREFIX .. (#list > 0 and table.concat(list, ", ") or "nothing to remind you of"))
  end)
  button("Make tracking macro", function() makeTrack() end)
  endButtons()

  win:SetHeight(-y + 10)
  -- A new frame starts shown; the toggle below decides.
  win:Hide()
  win:SetScript("OnShow", refreshWindow)
  win:SetScript("OnHide", function() if moving then setBossMoving(false) end end)
end

local function toggleWindow()
  if not win then buildWindow() end
  if win:IsShown() then win:Hide() else win:Show() end
end

SLASH_TRUESHOT1 = "/trueshot"
SLASH_TRUESHOT2 = "/ts"
SlashCmdList.TRUESHOT = function(msg)
  local db = TrueshotDB
  msg = strtrim and strtrim(msg or "") or (msg or "")
  local key, state = msg:match("^(%a+) (o[nf]f?)$")
  local TOGGLES = { summary = "summary", remind = "remind", boss = "boss", sting = "sting", autolog = "autolog", sound = "bossSound", autotrack = "autotrack", carrot = "carrot" }
  if key and TOGGLES[key] and (state == "on" or state == "off") then
    local on = state == "on"
    if key == "sting" then setSting(on) else db[TOGGLES[key]] = on end
    if key == "autolog" and on then autolog() end
    print(PREFIX .. key .. " " .. state)
  elseif msg == "" then
    toggleWindow()
  elseif msg == "remind" then
    local list = TrueshotReminders()
    print(PREFIX .. (#list > 0 and table.concat(list, ", ") or "nothing to remind you of"))
  elseif msg == "boss test" then
    TrueshotBossTest()
  elseif msg == "carrot test" then
    carrotTest()
  elseif msg == "boss move" then
    setBossMoving(not moving)
  elseif msg == "track" then
    makeTrack()
  elseif msg == "status" then
    print(PREFIX .. statusLine())
  else
    print(PREFIX .. "/ts opens the settings window. Commands: status, remind, boss test, boss move, track, "
      .. "and summary, remind, boss, sound, autotrack, sting, carrot or autolog followed by on or off.")
  end
  if win and win:IsShown() then refreshWindow() end
end
