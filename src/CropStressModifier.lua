-- ============================================================
-- CropStressModifier.lua
-- The drought yield loss per field, and the harvest hook that takes it.
--
-- Water model part D (#261): the loss is FAO-33's yield response to the
-- crop's transpiration shortfall (FAO-56 eq. 90, 1 - Ya/Ym = Ky (1 - ETa/ETm)).
-- Each SCS hour, a field whose crop is in its drought window adds part B's
-- transpiration amounts for the tick (SoilMoistureSystem sets lastTp, lastTa
-- in mm before this hour runs) to two sums:
--   sumTp += Tp
--   sumD  += Ky_w x m x (Tp - Ta)    m = difficulty x events x nutrients
-- loss       = min(cap, sumD / max(sumTp, TP_FLOOR_MM))
-- fieldStress = loss / cap           (the published value; 0 on land with no
--                                     owning farm, #263 and decision 1)
-- so keep = 1 - fieldStress x cap = 1 - loss at the harvest cut. Warnings and
-- cut-offs read the loss (getLoss), not fieldStress (decision 2).
-- The sums reset at sowing, at regrowth (#264: the growth state goes down)
-- and with no crop; not at the window's end. They do not move while growth
-- is disabled. Server only; clients read the synced fieldStress.
--
-- The harvest hook wraps Cutter.processCutterArea (see installHarvestHook).
-- ============================================================

CropStressModifier = CropStressModifier or {}
CropStressModifier.__index = CropStressModifier

-- ============================================================
-- LOGGING HELPER
-- g_logManager may be nil during early load; fall back to print().
-- ============================================================
local function csLog(msg)
    if g_logManager ~= nil then
        g_logManager:devInfo("[CropStress]", msg)
    else
        print("[CropStress] " .. tostring(msg))
    end
end

-- Maximum yield reduction at stress = 1.0 (full stress).
--
-- 0.30 is the GENTLE END of the existing 0.30-0.75 settings clamp, ruled by Arissani
-- 2026-07-30 when the harvest hook was found never to have installed. Every balance
-- observation ever made about this mod was made with the penalty inert, so the old
-- 0.60 describes a system nobody has actually played. Shipping the repair at the
-- gentle end avoids a surprise tax on existing saves mid-season; the full value is
-- routed to the suite balance pass, where it rises with every other magnitude
-- considered together rather than alone. This is a DEFAULT, not new machinery.
CropStressModifier.MAX_YIELD_LOSS = 0.30

-- Part D: the floor under the window's potential transpiration, mm (part B's
-- decision B-4). The first wilted hours of a window do not show as a full loss:
-- 10 mm of Tp all short on maize reads 10 %, not the cap.
CropStressModifier.TP_FLOOR_MM = 100

-- Part D: a crop with Ks below this in its window gets the CRITICAL alert.
CropStressModifier.KS_CRITICAL = 0.5

-- Decision 2 (2026-12-07): the warnings and cut-offs read the loss (a share of the
-- yield, getLoss), not fieldStress (the loss as a share of the Max Yield Loss
-- setting), so the setting does not move them. Each value is the old cut-off on the
-- stress scale times the default cap 0.30, so nothing changes at the default.
CropStressModifier.LOSS_HUD_MARK      = 0.045  -- HUD "!" (stress 0.15)
CropStressModifier.LOSS_DIALOG_MARK   = 0.06   -- irrigation schedule dialog "!" (stress 0.2)
CropStressModifier.LOSS_PDA_WARNING   = 0.06   -- PDA mean stress colour, yellow (stress 0.2)
CropStressModifier.LOSS_PDA_CRITICAL  = 0.15   -- PDA mean stress colour, red (stress 0.5)
-- The PDA irrigation rows tested the floored percent (floor(stress x 100) > 20, > 50),
-- which is stress 0.21 and 0.51 and up: loss 0.063 and 0.153 and up.
CropStressModifier.LOSS_PDA_ROW_WARNING  = 0.063
CropStressModifier.LOSS_PDA_ROW_CRITICAL = 0.153
CropStressModifier.LOSS_PDA_TIP       = 0.015  -- PDA "Stress is high" tip (stress 0.05)
CropStressModifier.LOSS_INFO_ALERT    = 0.003  -- consultant INFO alert (stress 0.01)
CropStressModifier.LOSS_CUT_MIN       = 0.003  -- harvest hook: no cut at or below (stress 0.01)
-- The consultant's risk score (dialog and PDA) used stress x 0.6; it now uses
-- min(1, loss / LOSS_RISK_SCALE) x 0.6, the same at the default cap.
CropStressModifier.LOSS_RISK_SCALE    = 0.30

-- Crop drought windows (config/cropStressDefaults.xml documents the same table).
-- key = lowercase FS25 fruit type name (g_fruitTypeManager:getFruitTypeByIndex(i).name,
-- e.g. "MAIZE" -> maize). Look windows up through CropStressModifier.getCropWindow,
-- never by indexing this table directly: it lowercases and resolves aliases.
-- SCS-T1: FS25 names these MAIZE / SOYBEAN / RICELONGGRAIN (MoreRealistic_FS25 and
-- FS25_CombineXP data/fruitTypes.xml). The old corn / soybeans keys never matched.
--
-- #251: a window with a `span` runs from the stage just before flowering (stem
-- extension, bud, tuber initiation) to the last green state before ripe: the stages
-- where a water deficit costs the most yield (FAO-33). The span is written as foliage
-- state NAMES and resolved to the state numbers of the loaded fruit type
-- (isInCriticalWindow), so a map that renumbers or skips states still meets it.
-- `stages` is then only the fallback for a fruit type that does not define the names;
-- for a crop with a span it holds the numbers the span gives on the base-game table
-- (data/foliage/<crop>/<crop>.xml, FS25 1.25.1.0). Base-game calendar of each span
-- (growth rules apply at the end of a period): wheat sown in early autumn is in it from
-- mid spring to early summer, maize sown in mid spring from mid to late summer.
-- Maize is the one exception to "last green state": its span ends at harvestReadyGreen
-- (silking and early grain fill) and leaves out harvestReadyGreen2 (late dent), where a
-- deficit costs little.
-- Crops without a span keep their numeric windows.
--
-- Part D: `ky` is the FAO-33 yield response factor of the window (Ky_w). Sources:
--   stage values, the mean of the window's stages (FAO Water Reports Y3655E Table 1;
--   maize from FAO-33 via Payero et al., USDA-ARS): wheat and spelt 0.55 (winter wheat
--   development 0.6, mid-season 0.5), maize 1.0 (flowering 1.5, yield formation 0.5),
--   soybean 0.9 (0.8, 1.0), sunflower 0.9 (1.0, 0.8), potato 0.7 (mid-season), pinto
--   and green bean 0.9 (beans 1.1, 0.75), cotton 0.5 (development), sugarcane 0.5;
--   seasonal only (FAO-56 Table 24; it overstates a short window): sugar beet 1.0,
--   sorghum 0.9, pea 1.15, onion 1.1, alfalfa 1.1;
--   no FAO value (decision D-5, an estimate): barley, oat, rye, triticale 0.55 (as
--   winter wheat), millet 0.9 (as sorghum), every other crop 1.0;
--   grass 0.45 (forage decision D3: today's grass loss size, about half of Ky 1.0).
-- Rice and long-grain rice have ky 0: no part D loss. They grow in paddies with the
-- engine's own water height, which a store at field capacity cannot judge.
local CEREAL_SPAN = { first = "greenMiddle2", last = "greenBig2" }
CropStressModifier.CROP_WINDOWS = {
    -- Base game crops
    wheat        = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.55 },
    barley       = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.55 },
    maize        = { stages = {4,5},     span = { first = "greenBig", last = "harvestReadyGreen" }, ky = 1.0 },
    canola       = { stages = {6,7,8},   span = CEREAL_SPAN, ky = 1.0 },
    sunflower    = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.9 },
    soybean      = { stages = {4,5,6},   span = CEREAL_SPAN, ky = 0.9 },
    sugarbeet    = { stages = {2,3,4},   ky = 1.0 },
    potato       = { stages = {4,5},     span = { first = "greenMiddle", last = "greenBig" }, ky = 0.7 },
    -- Small grains (rye, spelt and triticale are not base-game crops: the wheat span)
    oat          = { stages = {3,4},     span = { first = "greenMiddle", last = "greenBig" }, ky = 0.55 },
    rye          = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.55 },
    spelt        = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.55 },
    triticale    = { stages = {5,6,7},   span = CEREAL_SPAN, ky = 0.55 },
    -- Drought-tolerant row crops
    sorghum      = { stages = {3,4},     span = { first = "greenMiddle", last = "greenBig" }, ky = 0.9 },
    millet       = { stages = {3,4,5},   ky = 0.9 },
    -- High-water row crops. Rice is not changed by #251: base-game rice grows in flooded
    -- paddies with the engine's own water rules (rice.xml min/maxWaterLitersPerSqm), which
    -- this mod's soil moisture does not model. Its window needs its own review (its
    -- state 5 is harvestReady, so {3,4,5} still holds the ripe state).
    rice         = { stages = {3,4,5},   ky = 0 },
    ricelonggrain = { stages = {3,4,5},  ky = 0 },
    sugarcane    = { stages = {3,4,5},   ky = 0.5 },
    cotton       = { stages = {3,4,5},   ky = 0.5 },
    -- Legumes
    pintobean    = { stages = {3,4},     ky = 0.9 },
    pea          = { stages = {2,3},     ky = 1.15 },
    lentil       = { stages = {2,3},     ky = 1.0 },
    -- Forage & cover crops
    alfalfa      = { stages = {2,3,4},   ky = 1.1 },
    clover       = { stages = {2,3},     ky = 1.0 },
    grass        = { stages = {1,2,3},   ky = 0.45 },
    buckwheat    = { stages = {2,3,4},   ky = 1.0 },
    -- Industrial / specialty
    hemp         = { stages = {2,3,4},   ky = 1.0 },
    miscanthus   = { stages = {2,3,4},   ky = 1.0 },
    poplar       = { stages = {2,3},     ky = 1.0 },
    mint         = { stages = {2,3,4},   ky = 1.0 },
    -- Root vegetables
    onion        = { stages = {2,3,4},   ky = 1.1 },
    carrot       = { stages = {2,3,4},   ky = 1.0 },
    beetroot     = { stages = {2,3,4},   ky = 1.0 },
    parsnip      = { stages = {2,3,4},   ky = 1.0 },
    -- Leafy / pod vegetables
    spinach      = { stages = {1,2,3},   ky = 1.0 },
    greenbean    = { stages = {2,3,4},   ky = 0.9 },
}

-- Other names a map or mod may use for a crop above -> its canonical key. An alias
-- must never also be a CROP_WINDOWS key, or it would shadow the canonical entry.
-- silagemaize / winterwheat / winterbarley are separate fruit types in some mods
-- (FS25_CombineXP data/fruitTypes.xml) for the same species as the base crop.
CropStressModifier.CROP_WINDOW_ALIASES = {
    corn         = "maize",
    soybeans     = "soybean",
    silagemaize  = "maize",
    winterwheat  = "wheat",
    winterbarley = "barley",
}

-- Fruit names already reported as having no window: name -> true. Module-level so a
-- savegame reload in the same session does not report them again.
CropStressModifier._unknownFruitLogged = CropStressModifier._unknownFruitLogged or {}

--- The stress window for a fruit name, or nil. Case-insensitive ("MAIZE", "Maize",
--- "maize") and alias-aware ("corn"). Every reader of CROP_WINDOWS goes through here.
---@param name string|nil
---@return table|nil
function CropStressModifier.getCropWindow(name)
    if type(name) ~= "string" then return nil end
    local key = name:lower()
    local windows = CropStressModifier.CROP_WINDOWS
    return windows[key] or windows[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""]
end

-- #251: resolved spans per upper-case fruit name: { first = n, last = n }, or false
-- when the fruit type does not define a span name (then the numeric stages apply).
-- Keyed by the FRUIT name, not the window key: an alias crop (winterwheat) resolves on
-- its own fruit type. Cleared by resetWindowCache() (initialize: a new mission can have
-- other fruit types).
CropStressModifier._windowSpanCache = {}

function CropStressModifier.resetWindowCache()
    CropStressModifier._windowSpanCache = {}
end

--- The resolved span of a fruit's window, or nil when the numeric stages apply.
local function resolvedSpan(name, window)
    if window.span == nil or GrowthStageSpans == nil then return nil end
    local key = name:upper()
    local cache = CropStressModifier._windowSpanCache
    local hit = cache[key]
    if hit ~= nil then return hit or nil end
    local ftm = g_fruitTypeManager
    if ftm == nil or type(ftm.getFruitTypeByName) ~= "function" then return nil end
    local ok, desc = pcall(ftm.getFruitTypeByName, ftm, key)
    -- No fruit type of that name (yet): the numbers, and ask again next time.
    if not ok or type(desc) ~= "table" then return nil end
    local first, last = GrowthStageSpans.resolve(desc, window.span)
    if first == nil then
        cache[key] = false
        csLog(string.format(
            "Fruit type %s does not define the growth states %s to %s in that order; its drought window uses the state numbers {%s}",
            key, tostring(window.span.first), tostring(window.span.last), table.concat(window.stages, ",")))
        return nil
    end
    local span = { first = first, last = last }
    cache[key] = span
    return span
end

--- Whether growthState is one of the crop's critical stages.
---@return boolean inWindow, table|nil window
function CropStressModifier.isInCriticalWindow(name, growthState)
    local window = CropStressModifier.getCropWindow(name)
    if window == nil or type(growthState) ~= "number" then return false, window end
    local span = resolvedSpan(name, window)
    if span ~= nil then
        return growthState >= span.first and growthState <= span.last, window
    end
    for _, s in ipairs(window.stages) do
        if growthState == s then return true, window end
    end
    return false, window
end

--- Part D: the display threshold of a crop, on the published 0..1 scale (0 =
--- wilting point, 0.8 = field capacity): 0.8 x (1 - p), the value below which a
--- crop on a 1.0 m root zone transpires below its full rate. p is part B's
--- (CropCoefficient, FAO-56 Table 22, at ETc 5 mm per day), looked up by the
--- window's own key, so an alias (corn, silagemaize) gets its crop's p. A crop
--- with no row: CropCoefficient's default p. nil without a window.
---@param name string|nil fruit type name
---@return number|nil
function CropStressModifier.displayCriticalMoisture(name)
    local window = CropStressModifier.getCropWindow(name)
    if window == nil then return nil end
    local p = 0.55
    if CropCoefficient ~= nil and type(CropCoefficient.getRow) == "function" then
        local key = name:lower()
        key = CropStressModifier.CROP_WINDOW_ALIASES[key] or key
        local row = CropCoefficient.getRow(key)
        if row ~= nil and type(row.p) == "number" then
            p = row.p
        elseif type(CropCoefficient.DEFAULT_INPUTS) == "table" and type(CropCoefficient.DEFAULT_INPUTS.p) == "number" then
            p = CropCoefficient.DEFAULT_INPUTS.p
        end
    end
    local fc = (WaterBalance ~= nil and type(WaterBalance.FC_VALUE) == "number") and WaterBalance.FC_VALUE or 0.8
    return fc * (1 - p)
end

--- Part D: true while the game's growth is disabled (GrowthMode.DISABLED, read
--- through g_currentMission.growthSystem:getGrowthMode()). The drought sums do not
--- move then: no crop leaves its state, and a player could otherwise pause growth
--- after a drought and irrigate to dilute it. A missing system or a failed read
--- counts as growth running.
function CropStressModifier.isGrowthDisabled()
    local mission = g_currentMission
    if mission == nil or GrowthMode == nil or GrowthMode.DISABLED == nil then return false end
    local gs = mission.growthSystem
    if type(gs) ~= "table" or type(gs.getGrowthMode) ~= "function" then return false end
    local ok, mode = pcall(gs.getGrowthMode, gs)
    return ok and mode == GrowthMode.DISABLED
end

-- Whether the harvest hook has been installed (static flag, module-level)
CropStressModifier.harvestHookInstalled = false

-- ============================================================
-- THE CROP ON A FIELD NOW (#256)
-- ============================================================
-- field.fieldState is the engine's own copy. The engine refreshes it in each growth
-- period for fields that no player owns, but not for the player's own fields: in game
-- it kept the crop and the stage of its last refresh (the load, or a field update task)
-- through sowing, growth periods, a harvest, a save and a reload. So the mod keeps its
-- own FieldState for each field and updates it at
-- field.posX/posZ (the point the engine itself uses) before each read. It never
-- writes or updates the shared field.fieldState. FieldState.new():update(x, z) is the
-- read that Soil Fertilizer and Farm Tablet use.
-- One sample point: a field with two crops reads the crop at posX/posZ only.
CropStressModifier._liveFieldStates = setmetatable({}, { __mode = "k" })

--- The crop name a screen shows when the point cannot be read. It is not "no crop".
CropStressModifier.UNREAD_CROP = "?"

--- The crop and the growth stage on the field now.
--- Returns fruitTypeIndex (0 = no crop), growthState; or nil when the point cannot be
--- read this time (the caller then changes nothing).
---@return number|nil, number|nil
function CropStressModifier.readFieldCrop(field)
    if type(field) ~= "table" then return nil end
    if FieldState == nil or type(FieldState.new) ~= "function"
        or type(field.posX) ~= "number" or type(field.posZ) ~= "number" then
        -- No engine class (the offline test bench) or no read point (not seen in game):
        -- the held state, as before #256.
        local held = field.fieldState
        if type(held) ~= "table" then return nil end
        return held.fruitTypeIndex, held.growthState
    end
    local states = CropStressModifier._liveFieldStates
    local state = states[field]
    if state == nil then
        local ok, made = pcall(FieldState.new)
        if not ok or type(made) ~= "table" then return nil end
        state = made
        states[field] = state
    end
    local ok = pcall(state.update, state, field.posX, field.posZ)
    if not ok then
        states[field] = nil     -- the next read starts from a new object
        return nil
    end
    if state.isValid == false then return nil end
    return state.fruitTypeIndex, state.growthState
end

function CropStressModifier.new(manager)
    local self = setmetatable({}, CropStressModifier)
    self.manager = manager

    -- Per-field accumulated stress: fieldId → float (0.0–1.0)
    self.fieldStress = {}

    -- Per-field last seen fruitTypeIndex: fieldId → int
    -- Used to detect when a new crop is planted after harvest so that
    -- accumulated stress from the previous crop does not bleed into the new one.
    self.lastFruitTypeIndex = {}

    -- Per-field last seen growth state. The engine's cut states sit above the
    -- growing states, so a growth state LOWER than the last one means the next
    -- crop was sown or the regrowth started; the stress of the previous crop
    -- must not carry into it (R-88).
    self.lastGrowthState = {}

    -- Part D: the drought sums of the field's current crop, mm, server only.
    -- sumTp: potential transpiration in the drought window. sumD: the shortfall
    -- (Tp - Ta), each tick's amount times the crop's Ky_w and the multiplier m of
    -- that tick, so the loss is sumD / max(sumTp, floor) with no crop read.
    self.sumTp = {}
    self.sumD = {}
    -- Part D: csForceStress holds the loss at the cap until the next reset.
    self.forced = {}
    -- Part D: false until the saved sums are restored (or there are none to
    -- restore). Before that, a cap change does not recompute fieldStress.
    self.sumsReady = false

    -- When FS25_RealisticWeather is present, its getHarvestScaleMultiplier hook
    -- handles the yield penalty. We skip our Cutter.processCutterArea reduction
    -- to avoid stacking. Stress still accumulates for HUD display.
    self.rwModeActive = false

    -- External multiplier applied on top of settings rateMultiplier.
    -- Set by CropStressManager when FS25_RandomWorldEvents is active.
    self.rweMultiplier = 1.0

    self.isInitialized = false
    return self
end

function CropStressModifier:initialize()
    self.isInitialized = true
    -- Re-arm the one-shot "first reduction" log per mission load. The hook itself is
    -- installed once per game process, so without this a second savegame loaded in the
    -- same session would never print its proof line.
    CropStressModifier._loggedFirstReduction = false
    -- #251: resolve the drought window spans against this mission's fruit types.
    CropStressModifier.resetWindowCache()
end

-- ============================================================
-- HOURLY STRESS ACCUMULATION
-- Called by CropStressManager:onHourlyTick()
-- ============================================================
--- SCS-037: `elapsedHours` is how many in-game hours this tick stands for. Part D
--- does not multiply by it: part B's Tp and Ta are already the totals of the
--- whole span (a 72-hour tick adds what 72 one-hour ticks add).
---@param elapsedHours number|nil
function CropStressModifier:hourlyUpdate(elapsedHours)
    if not self.isInitialized then return end
    -- #254: no g_currentMission.fieldManager check here. It is nil in FS25 (the field
    -- manager is g_fieldManager), and this hour reads only the manager's fieldById map.

    local hours = math.max(1, math.floor(tonumber(elapsedHours) or 1))

    local soilSystem = self.manager.soilSystem
    if soilSystem == nil then return end

    -- Use the manager's pre-built fieldId→field map (built in lateInitialize).
    -- Avoids rebuilding it every hour and eliminates the getFieldByIndex trap:
    -- getFieldByIndex(n) returns fields[n] (array index), NOT the field with fieldId==n.
    local fieldById = (self.manager ~= nil) and self.manager.fieldById or {}

    -- RSF-F245 item 6: refresh before reading the slots; a field with no current
    -- value is skipped this hour (no sums, no reset).
    if type(soilSystem.refreshForPublication) == "function" then
        soilSystem:refreshForPublication()
    end
    -- Part D: read once for the whole hour.
    self._growthDisabledThisHour = CropStressModifier.isGrowthDisabled()
    for fieldId, data in pairs(soilSystem.fieldData) do
        local field = fieldById[fieldId]
        if field ~= nil and data.aggregateState ~= "UNAVAILABLE" and type(data.moisture) == "number" then
            self:processFieldStress(field, fieldId, data.moisture, hours)
        end
        -- If field not in map this tick, skip silently — map will be rebuilt on next lateInitialize
    end
    self._growthDisabledThisHour = nil
    -- Decision 1: publish every field once an hour, also outside its window and with
    -- no reading this hour, so a field that is sold shows no loss and a field that is
    -- bought shows its window's loss again within the hour (the owner-change message
    -- does it at once where the engine sends it).
    self:refreshAll()
end

--- Part D: clear a field's drought state (sums, forced flag, published stress).
--- Sowing, regrowth, no crop, resetStress and the old-water-model reset use it.
function CropStressModifier:clearDrought(fieldId)
    self.fieldStress[fieldId] = 0
    self.sumTp[fieldId] = nil
    self.sumD[fieldId] = nil
    self.forced[fieldId] = nil
end

--- Part D: the field's loss as a share of the yield (0..cap) from its sums. A
--- forced field is at the cap.
---@return number
function CropStressModifier:getDroughtLoss(fieldId)
    local cap = self:getMaxYieldLoss()
    if self.forced[fieldId] then return cap end
    local tp = self.sumTp[fieldId] or 0
    local d = self.sumD[fieldId] or 0
    if d <= 0 then return 0 end
    return math.min(cap, d / math.max(tp, CropStressModifier.TP_FLOOR_MM))
end

--- Decision 1 (2026-12-07, #263 with part D): false when the field's farmland has
--- no owning farm (mission or NPC land, stored as farm 0). Such land shows no loss
--- and takes no cut, but its sums still run, so a field sold in a drought and
--- bought back (or an NPC field bought mid-window) carries the whole window's loss.
--- Stress is keyed by farmland id (CropStressManager:buildFieldMap). True when the
--- ownership helper or the farmland table is missing (no gate, as before #263).
function CropStressModifier:showsLoss(fieldId)
    local mgr = self.manager
    if mgr == nil or mgr.isFarmlandPlayerOwned == nil
       or g_farmlandManager == nil or g_farmlandManager.farmlandMapping == nil then
        return true
    end
    return fieldId ~= nil and mgr.isFarmlandPlayerOwned(fieldId) == true
end

--- Part D: set the published stress (loss / cap) of one field from its sums;
--- 0 on land with no owning farm (decision 1). Server only: a client has no sums
--- and reads the synced value.
function CropStressModifier:refreshStress(fieldId)
    if not self:showsLoss(fieldId) then
        self.fieldStress[fieldId] = 0
        return
    end
    local cap = self:getMaxYieldLoss()
    self.fieldStress[fieldId] = math.min(1.0, self:getDroughtLoss(fieldId) / cap)
end

--- Part D: refreshStress for every field with sums, a forced flag or a
--- published stress. Server only, and only once the saved sums are restored;
--- returns true when it ran.
function CropStressModifier:refreshAll()
    if g_server == nil or not self.sumsReady then return false end
    local ids = {}
    for id in pairs(self.fieldStress) do ids[id] = true end
    for id in pairs(self.sumTp) do ids[id] = true end
    for id in pairs(self.sumD) do ids[id] = true end
    for id in pairs(self.forced) do ids[id] = true end
    for id in pairs(ids) do self:refreshStress(id) end
    return true
end

--- Part D: the restore barrier has applied the saved sums (or found none); from
--- now on a cap change recomputes fieldStress. Recomputes every field once.
function CropStressModifier:markSumsRestored()
    self.sumsReady = true
    return self:refreshAll()
end

--- Part D (console csForceStress): hold the field's loss at the cap until its
--- next reset (sowing, regrowth, no crop). Server only.
function CropStressModifier:forceStress(fieldId)
    if g_server == nil or type(fieldId) ~= "number" then return false end
    self.forced[fieldId] = true
    self:refreshStress(fieldId)
    return true
end

---@param elapsedHours number|nil  SCS-037: hours this tick covers; part D reads
---  part B's span totals, so it is not used for the sums
function CropStressModifier:processFieldStress(field, fieldId, moisture, elapsedHours)
    -- #263 with part D (decision 1): the sums run on every field with a crop, owned or
    -- not; the crop's water is real. Mission and NPC land shows no loss and takes no
    -- cut: refreshStress publishes 0 there, and the harvest hook checks the owner.

    -- #256: the crop and the stage on the ground now, not the stale field.fieldState.
    -- An unreadable point changes nothing this hour (no reset, no stress).
    local fruitTypeIndex, liveGrowthState = CropStressModifier.readFieldCrop(field)
    if fruitTypeIndex == nil then return end

    local debug = self.manager ~= nil and self.manager.debugMode
    if fruitTypeIndex == 0 then
        -- No crop on this field: clear the sums and the stress so the next crop starts clean
        if (self.fieldStress[fieldId] or 0) > 0 or self.sumTp[fieldId] ~= nil or self.forced[fieldId] then
            self:clearDrought(fieldId)
            if debug then
                csLog(string.format("Field %d: no crop — drought sums and stress reset to 0", fieldId))
            end
        end
        -- Clear the last-seen crop and growth state so the next planting is fresh
        self.lastFruitTypeIndex[fieldId] = nil
        self.lastGrowthState[fieldId] = nil
        return
    end

    -- Detect crop change: player planted a new crop after harvest.
    -- The old fruitTypeIndex → new fruitTypeIndex transition means the sums and
    -- the stress of the previous crop must not carry over to the new one.
    local lastIndex = self.lastFruitTypeIndex[fieldId]
    if lastIndex ~= nil and lastIndex ~= fruitTypeIndex then
        local prevStress = self.fieldStress[fieldId] or 0
        self:clearDrought(fieldId)
        if debug then
            csLog(string.format(
                "Field %d: crop changed (fti %d → %d) — drought sums and stress reset from %.3f to 0",
                fieldId, lastIndex, fruitTypeIndex, prevStress
            ))
        end
    end
    self.lastFruitTypeIndex[fieldId] = fruitTypeIndex

    local fruitType = g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    if fruitType == nil then return end

    -- FS25 fruit names are uppercase ("WHEAT", "MAIZE"); getCropWindow lowercases.
    if type(fruitType.name) ~= "string" then return end
    local cropName = fruitType.name:lower()
    local window = CropStressModifier.getCropWindow(cropName)
    if window == nil then
        -- SCS-T1: a planted crop with no window takes no drought stress. Say so once
        -- per name, so the next naming mismatch shows up in log.txt instead of silently.
        if not CropStressModifier._unknownFruitLogged[cropName] then
            CropStressModifier._unknownFruitLogged[cropName] = true
            csLog(string.format("Fruit type %s has no stress window; it will not take drought stress", fruitType.name))
        end
        return
    end

    local growthState = liveGrowthState or 0
    if growthState == 0 then return end

    -- A harvest RAISES the growth state (maize 7 to cut state 10, grass 4 to cut
    -- state 5), so the stress is kept while the cut crop stands: the accrual reads
    -- one point of the field, and every cutter pass of one harvest must see the
    -- same stress. It is cleared when the state goes back down, which is the next
    -- crop sown on the stubble or the regrowth starting. Do it here rather than in
    -- the cutter hook, which fires on every pass of the same harvest (R-88).
    local lastGrowth = self.lastGrowthState[fieldId]
    if lastGrowth ~= nil and growthState < lastGrowth then
        local prevStress = self.fieldStress[fieldId] or 0
        self:clearDrought(fieldId)
        self.lastFruitTypeIndex[fieldId] = fruitTypeIndex
        if debug then
            csLog(string.format(
                "Field %d: growth restarted from stage %d to %d, drought sums and stress reset from %.3f to 0",
                fieldId, lastGrowth, growthState, prevStress
            ))
        end
    end
    self.lastGrowthState[fieldId] = growthState

    -- Part D: the sums move only inside the crop's drought window, only for a crop
    -- that takes a part D loss (rice: ky 0), and not while growth is disabled.
    -- Outside the window they stay as they are: the loss is set when the window
    -- closes and is kept to the harvest.
    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then return end
    local ky = tonumber(window.ky) or 0
    if ky <= 0 then return end
    local frozen = self._growthDisabledThisHour
    if frozen == nil then frozen = CropStressModifier.isGrowthDisabled() end
    if frozen then return end

    -- Part B's transpiration amounts of this tick (mm, already the span's totals
    -- and already x f), set by SoilMoistureSystem:hourlyUpdate earlier in the
    -- same onHourlyTick.
    local soil = self.manager ~= nil and self.manager.soilSystem or nil
    local data = soil ~= nil and soil.fieldData ~= nil and soil.fieldData[fieldId] or nil
    if data == nil then return end
    local tp = tonumber(data.lastTp) or 0
    local ta = tonumber(data.lastTa) or 0
    if tp ~= tp or ta ~= ta or tp <= 0 then return end
    local short = math.max(0, tp - math.max(0, ta))

    -- m, per tick: difficulty x world events x nutrients. An event or a setting
    -- that changes mid-window changes only the hours after it.
    local m = (self.rateMultiplier or 1.0) * (self.rweMultiplier or 1.0)
        / self:_nutrientAvailability(fieldId)

    self.sumTp[fieldId] = (self.sumTp[fieldId] or 0) + tp
    self.sumD[fieldId] = (self.sumD[fieldId] or 0) + ky * m * short
    self:refreshStress(fieldId)

    if debug then
        local sumTp, sumD = self.sumTp[fieldId], self.sumD[fieldId]
        csLog(string.format(
            "Drought field %d (%s stage %d): Tp %.2f mm, Ta %.2f mm, sumTp %.1f mm, sumD %.2f mm, "
            .. "deficit %.3f, Ky %.2f, m %.2f, loss %.1f%% (moisture %.1f%%)",
            fieldId, cropName, growthState, tp, ta, sumTp, sumD,
            sumD / ky / math.max(sumTp, CropStressModifier.TP_FLOOR_MM), ky, m,
            self:getDroughtLoss(fieldId) * 100, (tonumber(moisture) or 0) * 100
        ))
    end
end

--- [SF-73] The availability base from Soil's crop-relative FIELD_REPORT
--- (SoilFertilitySystem:getCropNutrientRelationship(fieldId), no coordinates):
--- three BELOW keep 0.70, one or two BELOW keep 0.85, an APPROACHING nutrient
--- interpolates from 1 at its lower edge to 0.85 one window below, IDEAL and ABOVE
--- contribute 1. Returns nil for anything but a COMPLETE field report (a missing
--- getter, another scope, a missing nutrient, UNDETERMINED, an unusable distance),
--- so the caller takes the whole legacy path rather than mixing scopes. A vehicle
--- footprint (scope FOOTPRINT) never reaches this: only FIELD_REPORT is accepted.
---@return number|nil
function CropStressModifier.relationshipAvailability(rel)
    if type(rel) ~= "table" or rel.scope ~= "FIELD_REPORT" or type(rel.nutrients) ~= "table" then return nil end
    local below, approach = 0, 1.0
    for _, n in ipairs({ "N", "P", "K" }) do
        local x = rel.nutrients[n]
        if type(x) ~= "table" then return nil end
        local kind = x.relationship
        if kind == "BELOW" then
            below = below + 1
        elseif kind == "APPROACHING" then
            local d, w = x.approachingDistance, x.approachingWidth
            if type(d) ~= "number" or type(w) ~= "number" or d ~= d or w ~= w or w <= 0 then return nil end
            local fraction = math.max(0, math.min(1, d / w))
            approach = math.min(approach, 1 - 0.15 * fraction)
        elseif kind ~= "IDEAL" and kind ~= "ABOVE" then
            return nil
        end
    end
    if below == 3 then return 0.70 end
    if below > 0 then return 0.85 end
    return approach
end

-- The nutrient-availability factor for a field, 0.70..1.0 (neutral 1.0). Part D
-- divides each tick's shortfall by it (the nutrient part of m): a field whose SF
-- nutrients sit below the crop's window loses more for the same water shortfall.
-- A pull-only read of SF; SF absent or a nil read is neutral, and this never
-- writes SF (the single-writer firewall). [SF-73] A complete crop-relative
-- FIELD_REPORT decides; without one, the legacy Poor count of getFieldInfo does.
-- Part D removed the moisture-extreme term (below 0.30 and above 0.90): part B's
-- Ks already falls as the store empties, and the extra divide counted dryness twice.
function CropStressModifier:_nutrientAvailability(fieldId)
    local availability = 1.0
    pcall(function()
        local sf = g_currentMission ~= nil and g_currentMission.soilFertilityManager
        if sf == nil or sf.soilSystem == nil then return end
        if type(sf.soilSystem.getCropNutrientRelationship) == "function" then
            local okRel, rel = pcall(sf.soilSystem.getCropNutrientRelationship, sf.soilSystem, fieldId)
            local fromReport = okRel and CropStressModifier.relationshipAvailability(rel) or nil
            if fromReport ~= nil then
                availability = fromReport
                return
            end
        end
        if sf.soilSystem.getFieldInfo == nil then return end
        local info = sf.soilSystem:getFieldInfo(fieldId)
        if info == nil then return end
        local poor = 0
        for _, k in ipairs({ "nitrogen", "phosphorus", "potassium" }) do
            local v = info[k]
            if v ~= nil and v.status == "Poor" then poor = poor + 1 end
        end
        availability = (poor == 3) and 0.70 or (poor > 0) and 0.85 or 1.0
    end)
    if type(availability) ~= "number" or availability ~= availability or availability < 0.70 then
        availability = 0.70
    elseif availability > 1.0 then
        availability = 1.0
    end
    return availability
end

-- ============================================================
-- GETTERS
-- ============================================================
function CropStressModifier:getStress(fieldId)
    return self.fieldStress[fieldId] or 0.0
end

--- Decision 2: the published loss, a share of the yield (0..cap): fieldStress x the
--- cap, the loss the harvest takes. Clients have it too (synced stress and cap).
--- Warnings and cut-offs compare this with the LOSS_* values, so the Max Yield Loss
--- setting does not move them.
function CropStressModifier:getLoss(fieldId)
    return self:getStress(fieldId) * self:getMaxYieldLoss()
end

--- Decision 2: a loss as the consultant's risk score reads it, 0..1: the loss over
--- LOSS_RISK_SCALE (0.30), capped at 1. At the default cap it equals the stress.
function CropStressModifier.lossRiskTerm(loss)
    local v = (tonumber(loss) or 0) / CropStressModifier.LOSS_RISK_SCALE
    if v ~= v or v < 0 then return 0 end
    return math.min(1.0, v)
end

function CropStressModifier:resetStress(fieldId)
    self:clearDrought(fieldId)
    self.lastFruitTypeIndex[fieldId] = nil
    if self.lastGrowthState ~= nil then self.lastGrowthState[fieldId] = nil end
end

-- Returns estimated yield impact as a display string, e.g. "-18%".
-- Uses the instance method (not the class constant) so the player's
-- configured max yield loss setting is reflected in dialog display.
function CropStressModifier:getYieldImpactString(fieldId)
    local stress = self:getStress(fieldId)
    local loss = stress * self:getMaxYieldLoss() * 100
    if loss < 0.5 then return "0%" end
    return string.format("-%.0f%%", loss)
end

-- ============================================================
-- POSITION → FIELD ID HELPER
-- FS25 confirmed pattern: g_farmlandManager:getFarmlandAtWorldPosition(x, z)
-- returns the farmland object; farmland.id is the field identifier.
-- (field:containsPoint() does not exist in FS25.)
-- ============================================================
function CropStressModifier.getFieldIdAtPosition(x, z)
    if g_farmlandManager == nil then return nil end
    local farmland = g_farmlandManager:getFarmlandAtWorldPosition(x, z)
    return farmland and farmland.id or nil
end

-- ============================================================
-- HARVEST HOOK INSTALLATION
-- Called from main.lua at module-load time (before vehicles exist).
--
-- FS25 harvest flow (confirmed from SDK):
--   Cutter:processCutterArea(workArea, dt)
--     → calls FSDensityMapUtil.cutFruitArea  (removes crop from density map)
--     → calls g_currentMission:getHarvestScaleMultiplier(...)
--     → stores: spec.workAreaParameters.lastMultiplierArea += area * multiplier
--   Combine reads lastMultiplierArea each update and calls addFillUnitFillLevel
--
-- We hook processCutterArea and scale lastMultiplierArea by our stress keep-factor.
-- This is equivalent to reducing yield — the combine receives less grain per pass.
--
-- HarvestingMachine does NOT exist in FS25. setFillUnitFillLevel does NOT exist.
-- ============================================================
-- WHY PATCHING THE CLASS ALONE IS NOT ENOUGH (certified 2026-07-30).
--
-- `SpecializationUtil.registerFunction(objectType, funcName, func)` does exactly
-- `objectType.functions[funcName] = func` (Community LUADOC, SpecializationUtil.md:473),
-- and Cutter registers processCutterArea that way (Cutter.md:2206). The pointer is
-- COPIED into each vehicle type's function table at type-registration time, and
-- instances resolve through their type. So assigning Cutter.processCutterArea afterwards
-- patches a table nothing reads: the hook reported "installed" and its wrapper was never
-- once invoked, while SoilFertilizer's Combine.addCutterArea hook fired on the same cuts.
-- Measured on savegame14 with stress forced to 1.0: no reduction and not even a
-- diagnostic line, because the wrapper simply never ran.
--
-- SoilFertilizer already solved this and its two-layer shape is what we copy here
-- (see HookManager.lua "Layer 2: patch g_vehicleTypeManager.types[*].functions"):
--   Layer 1: the class, so any type registered LATER picks the wrapper up.
--   Layer 2: every already-registered vehicle type carrying the cutter spec.
-- ============================================================
function CropStressModifier.installHarvestHook()
    if CropStressModifier.harvestHookInstalled then return end
    if Cutter == nil then
        csLog("Cutter specialization not found — harvest hook skipped")
        return
    end
    if Cutter.processCutterArea == nil then
        csLog("Cutter.processCutterArea not found — harvest hook skipped")
        return
    end

    -- Factory so the identical body wraps whatever chain sits beneath it, at either
    -- layer, without duplicating the logic.
    local function makeWrapper(chainFn)
        return Utils.overwrittenFunction(chainFn,
        function(self, superFunc, workArea, dt)
            -- Capture accumulated multiplier area before this cut pass
            local spec = self.spec_cutter
            local multAreaBefore = spec ~= nil and spec.workAreaParameters ~= nil
                and spec.workAreaParameters.lastMultiplierArea or 0

            local lastArea, totalArea = superFunc(self, workArea, dt)

            -- Why this reports instead of returning silently: this hook spent its whole
            -- life installed-but-never-called, and when the install was finally fixed it
            -- STILL produced no yield change with no way to see which gate closed. Every
            -- exit below is a legitimate no-op, but an unexplained no-op is what cost us
            -- the original bug. CropStressModifier._diag throttles to once per 2s per
            -- vehicle so the harvest path stays cheap.
            local function diag(reason, fieldId, stress)
                local now = (g_currentMission and g_currentMission.time) or 0
                if (now - (self._csDiagAt or 0)) < 2000 then return end
                self._csDiagAt = now
                csLog(string.format("[HarvestDiag] no reduction: %s (fieldId=%s stress=%s cap=%s)",
                    reason, tostring(fieldId), tostring(stress),
                    tostring(g_cropStressManager and g_cropStressManager.stressModifier
                             and g_cropStressManager.stressModifier:getMaxYieldLoss())))
            end

            -- No area cut this pass, or manager not ready — nothing to do.
            -- This one reports too. It is the ONLY path that was left silent, which meant
            -- "wrapper never ran" and "wrapper ran but cut nothing" looked identical from
            -- the log, and distinguishing those two is the whole diagnostic question.
            if lastArea == nil or lastArea <= 0 then
                diag("wrapper ran but lastArea was nil/zero", nil, nil)
                return lastArea, totalArea
            end
            if g_cropStressManager == nil or not g_cropStressManager.isInitialized then
                diag("manager not initialized", nil, nil)
                return lastArea, totalArea
            end
            -- [MAINTENANCE row 269] The master switch: off stops the stress simulation, so a cut
            -- taken while SCS is switched off gets no SCS reduction from the stress it froze at.
            if g_cropStressManager.isSwitchedOff ~= nil and g_cropStressManager:isSwitchedOff() then
                diag("SCS switched off", nil, nil)
                return lastArea, totalArea
            end

            local stressModifier = g_cropStressManager.stressModifier

            -- SCS-018 RW unwind: the harvest penalty is OURS on every map now.
            -- RealisticWeather is a read-only weather source; its moisture grid
            -- and its yield hook are neither read nor deferred to. (The old
            -- rwModeActive step-aside was removed with the unwind.)

            -- Identify field from the cut position
            local xs, _, zs = getWorldTranslation(workArea.start)
            local fieldId = CropStressModifier.getFieldIdAtPosition(xs, zs)
            if fieldId == nil then
                diag("no farmland resolved at cut position", nil, nil)
                return lastArea, totalArea
            end

            -- A mission or NPC field has no owning farm and cannot be irrigated,
            -- so a harvest there must never take the drought yield cut (R-87). Read
            -- at the cut, so land sold since the last stress hour takes no cut either.
            if g_cropStressManager.isFarmlandPlayerOwned ~= nil
               and g_farmlandManager ~= nil and g_farmlandManager.farmlandMapping ~= nil
               and not g_cropStressManager.isFarmlandPlayerOwned(fieldId) then
                diag("mission or NPC land, no yield cut", fieldId, nil)
                return lastArea, totalArea
            end

            -- Decision 2: the cut reads the loss (fieldStress x cap), and a loss at or
            -- below LOSS_CUT_MIN (0.3 % of the yield) takes no cut at any cap setting.
            local stress = stressModifier:getStress(fieldId)
            local loss = stressModifier:getLoss(fieldId)
            if loss <= CropStressModifier.LOSS_CUT_MIN then
                -- The id-space trap: csForceStress takes whatever number was typed, while
                -- this resolves g_farmlandManager:getFarmlandAtWorldPosition(...).id. If
                -- those differ, stress reads 0 here while SoilFertilizer's panel (which
                -- passes its own fieldId) correctly shows a reduction. Printing the
                -- RESOLVED id is what tells the two apart.
                diag("loss at or below 0.3 % for the resolved field", fieldId, stress)
                return lastArea, totalArea
            end

            -- Scale the grain added during this pass.
            -- lastMultiplierArea was incremented by superFunc; we reduce that delta.
            if spec ~= nil and spec.workAreaParameters ~= nil then
                local keepFactor = 1.0 - loss
                local added = spec.workAreaParameters.lastMultiplierArea - multAreaBefore
                if added > 0 then
                    spec.workAreaParameters.lastMultiplierArea = multAreaBefore + added * keepFactor
                end

                -- The FIRST reduction of a session always logs, then it falls back to
                -- debugMode. One line is enough to prove the feature is alive without
                -- needing csDebugLog enabled at the right moment (that ordering cost three
                -- test runs), and without spamming a normal harvest afterwards.
                if not CropStressModifier._loggedFirstReduction or g_cropStressManager.debugMode then
                    CropStressModifier._loggedFirstReduction = true
                    csLog(string.format(
                        "Harvest field %d: stress=%.2f → yield reduced by %.0f%% (area %.1f → %.1f)",
                        fieldId, stress, (1.0 - keepFactor) * 100,
                        added, added * keepFactor
                    ))
                end
            end

            return lastArea, totalArea
        end)
    end

    -- Layer 1: the class, for any vehicle type registered after this point.
    Cutter.processCutterArea = makeWrapper(Cutter.processCutterArea)

    -- Layer 2: every already-registered vehicle type that carries the cutter spec.
    -- This is the layer that actually makes the reduction happen, because existing
    -- types already hold their own copy of the original pointer.
    local typesPatched, typesSeen = 0, 0
    if g_vehicleTypeManager and g_vehicleTypeManager.types then
        for _, typeDef in pairs(g_vehicleTypeManager.types) do
            typesSeen = typesSeen + 1
            local hasCutter = typeDef.specializationsByName ~= nil
                              and typeDef.specializationsByName.cutter ~= nil
            if hasCutter and typeDef.functions ~= nil
               and type(typeDef.functions.processCutterArea) == "function" then
                typeDef.functions.processCutterArea = makeWrapper(typeDef.functions.processCutterArea)
                typesPatched = typesPatched + 1
            end
        end
    end

    -- Layer 3: live vehicle INSTANCES carrying the cutter spec.
    --
    -- UNVERIFIED IN-GAME as of 2026-07-30. Added because Layers 1+2 patched the class
    -- and 10/156 vehicle types and the wrapper STILL never ran on the active cutter:
    -- a harvest at forced stress 1.0 produced no reduction and no diagnostic at all.
    -- Instance patching is the shape SoilFertilizer uses successfully for the very same
    -- harvest path (HookManager.installYieldModifierHook logs "N existing combines
    -- patched"), and an instance assignment shadows the type function, so it wins
    -- regardless of how the type tables were populated.
    --
    -- Kept ALONGSIDE layers 1+2 rather than replacing them: a cutter attached or bought
    -- after this sweep is not covered here, and the type patch is what catches those.
    local instancesPatched = 0
    local vehicleSystem = g_currentMission and g_currentMission.vehicleSystem
    if vehicleSystem and vehicleSystem.vehicles then
        for _, vehicle in pairs(vehicleSystem.vehicles) do
            if vehicle.spec_cutter ~= nil and type(vehicle.processCutterArea) == "function"
               and not vehicle._csCutterPatched then
                vehicle.processCutterArea = makeWrapper(vehicle.processCutterArea)
                vehicle._csCutterPatched = true
                instancesPatched = instancesPatched + 1
            end
        end
    end

    CropStressModifier.harvestHookInstalled = true
    csLog(string.format(
        "Harvest yield hook installed on Cutter.processCutterArea (class + %d/%d vehicle types + %d live instances patched)",
        typesPatched, typesSeen, instancesPatched))
    if typesPatched == 0 and instancesPatched == 0 then
        -- Loud, because this is the exact failure that made the hook a no-op before:
        -- "installed" with nothing actually wired is the state we must never ship again.
        csLog("WARNING: nothing was actually wired - the yield reduction will NOT apply. "
              .. "Check that g_vehicleTypeManager / vehicleSystem are populated at this point.")
    end
end

function CropStressModifier:delete()
    self.isInitialized = false
    -- Note: the harvest hook patch cannot be uninstalled without storing the original.
    -- On mod reload, the whole game restarts so this is not a concern.
end

-- SCS-018 RW unwind: the harvest penalty is ours on every map. RealisticWeather
-- remains a read-only weather source; nothing here defers to RW's yield hook.
-- Kept callable as a no-op so any wiring site stays safe.
function CropStressModifier:setRWMode(active)
    self.rwModeActive = false
end

-- Set stress rate multiplier from settings
function CropStressModifier:setRateMultiplier(multiplier)
    self.rateMultiplier = multiplier or 1.0
end

-- Set external multiplier from FS25_RandomWorldEvents active events.
-- Layered on top of rateMultiplier; reset to 1.0 when no event is active.
function CropStressModifier:setRWEMultiplier(multiplier)
    self.rweMultiplier = multiplier or 1.0
end

-- Set maximum yield loss from settings. Part D (decision D-3): the cap is a
-- ceiling on the loss, not a slope. On the server, once the saved sums are
-- restored, a changed cap recomputes every field's published stress (loss / cap),
-- so keep = 1 - loss is the same at every cap below the loss. A client only
-- stores the cap: it has no sums and waits for the server's stress push.
-- Returns true when the published stress was recomputed.
function CropStressModifier:setMaxYieldLoss(loss)
    local before = self.maxYieldLoss
    self.maxYieldLoss = math.max(0.30, math.min(0.75, loss or CropStressModifier.MAX_YIELD_LOSS))
    if before == self.maxYieldLoss then return false end
    return self:refreshAll()
end

-- Override MAX_YIELD_LOSS for settings compatibility
function CropStressModifier:getMaxYieldLoss()
    return self.maxYieldLoss or CropStressModifier.MAX_YIELD_LOSS
end
