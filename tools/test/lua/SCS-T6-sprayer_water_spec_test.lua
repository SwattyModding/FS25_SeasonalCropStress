-- SCS-T6-sprayer_water_spec_test.lua
-- Water from a vehicle sprayer reaches the soil.
--
-- When a sprayer with WATER in its tank sprays over a field, each moisture cell
-- under the work areas the engine processed in that tick must get the litres that
-- land on the field part of its ground, divided by the cell area, times 0.0024 per
-- mm, times 5 (the sprayer factor the maintainer defined in #56). Litres = the drop
-- in the tank in that tick. Saved vehicles and vehicles bought later behave the same.
--
-- THE ENGINE, as the Community LUADOC shows it, and as this bar copies it:
--   * Sprayer.registerFunctions puts Sprayer.processSprayerArea into each vehicle
--     type (Sprayer.md:2068, SpecializationUtil.md:473). Each vehicle copies the type
--     functions when it loads (Vehicle.md:3502), and each work area keeps
--     self[functionName] in workArea.processingFunction (WorkArea.md:665).
--   * WorkArea:onUpdateTick raises onStartWorkAreaProcessing, calls the stored
--     processingFunction of each active work area, then raises
--     onEndWorkAreaProcessing (WorkArea.md:804-923).
--   * SpecializationUtil.raiseEvent calls spec[eventName](object, ...) on the
--     specialization table at call time (SpecializationUtil.md:302-315).
--   * Sprayer:onStartWorkAreaProcessing sets usage, sprayFillType and sprayVehicle
--     (Sprayer.md:1601-1700); processSprayerArea calls
--     FSDensityMapUtil.updateSprayArea(sx,sz, wx,wz, hx,hz, ...) after the fill check
--     (Sprayer.md:1951-1976); onEndWorkAreaProcessing drains usage from sprayVehicle
--     when a work area was active (Sprayer.md:1216-1229).
-- The development code wraps only the class field Sprayer.processSprayerArea, which no
-- vehicle reads after its type is made, so it never runs.
--
-- The test drives the real CropStressManager restore barrier (which installs the
-- sprayer route), the real SprayerIntegration, the real SoilMoistureSystem write
-- door and the shared spreadLitres helper. It records every accepted write at
-- applyWaterAtCell and converts it back to litres with 0.0024 x 5 written here, not
-- read from the mod, so a changed factor fails.
--!load: src/integrations/OptionScalingResolver.lua, src/ReleaseGate.lua, src/maps/CropStressValueMap.lua, src/SoilMoistureSystem.lua, src/SoilMoistureSpread.lua, src/SprayerIntegration.lua, src/IrrigatorSectorIntegration.lua, src/SaveLoadHandler.lua, src/CropStressManager.lua

local PER_L  = 0.0024    -- moisture fraction per litre per square metre (1 L/m2 = 1 mm)
local FACTOR = 5         -- the sprayer factor of #56, kept by decision T6-D1 (a)
local CS     = 10        -- zone cell size, metres
local WATER, FERT = 7, 9 -- fill type indices
local RAIN_TYPE = "FS25_SeasonalCropStress.rwsmPlayRainstar"

local function group(name, fn)
  local ok, err = pcall(fn)
  if not ok then T.ok(name .. " [group crashed]", false, tostring(err)) end
end
local printed = {}
local realPrint = print
local function capture(fn)
  print = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
    printed[#printed + 1] = table.concat(parts, " ")
  end
  local ok, err = pcall(fn)
  print = realPrint
  if not ok then error(err, 0) end
end

-- ---- engine stubs ---------------------------------------------------------------------
math.atan2 = math.atan2 or function(y, x) return math.atan(y, x) end
-- A node is { x, z }.
function getWorldTranslation(node) return node.x, 0, node.z end
g_fillTypeManager = { getFillTypeIndexByName = function(_, n)
  if n == "WATER" then return WATER end
  if n == "FERTILIZER" then return FERT end
  return nil
end }
FillType = { UNKNOWN = 0, WATER = WATER, FERTILIZER = FERT }
ToolType = { UNDEFINED = 0 }
Utils = Utils or {}
Utils.overwrittenFunction = Utils.overwrittenFunction or function(oldFunc, newFunc)
  return function(self, ...) return newFunc(self, oldFunc, ...) end
end

-- Farmland 1 covers x and z from -100 to 300; the SCS field outline is 0..200.
g_farmlandManager = {
  getFarmlandAtWorldPosition = function(_, x, z)
    if x >= -100 and x < 300 and z >= -100 and z < 300 then return { id = 1 } end
    return nil
  end,
}

-- The engine's density map: it returns pixel counts (0.5 m pixels, 4 per m2), which
-- are not square metres.
local SPRAY_CALLS = 0
FSDensityMapUtil = { updateSprayArea = function(sx, sz, wx, wz, hx, hz, _sprayType, _amount)
  SPRAY_CALLS = SPRAY_CALLS + 1
  local a = math.abs((wx - sx) * (hz - sz) - (wz - sz) * (hx - sx))
  return a * 4, a * 4
end }

-- SpecializationUtil.raiseEvent as the engine has it (SpecializationUtil.md:302-315).
SpecializationUtil = SpecializationUtil or {}
function SpecializationUtil.raiseEvent(object, eventName, ...)
  for _, spec in ipairs(object.eventListeners[eventName]) do
    spec[eventName](object, ...)
  end
end

-- The engine's Sprayer, cut down to the lines this path uses.
Sprayer = {}
function Sprayer.onStartWorkAreaProcessing(self, dt)
  local p = self.spec_sprayer.workAreaParameters
  local idx = self:getSprayerFillUnitIndex()
  local fillType = self:getFillUnitFillType(idx)
  local usage = self:getSprayerUsage(fillType, dt)
  local level = self:getFillUnitFillLevel(idx)
  local sprayVehicle, sprayIdx = nil, nil
  if level > 0 then
    sprayVehicle, sprayIdx = self, idx
  elseif self.source ~= nil and self.source:getFillUnitFillLevel(1) > 0 then
    -- A fill type source (a front tank): the engine drains that vehicle instead.
    sprayVehicle, sprayIdx = self.source, 1
    fillType = self.source:getFillUnitFillType(1)
    usage = self:getSprayerUsage(fillType, dt)
    level = self.source:getFillUnitFillLevel(1)
  end
  p.sprayType = (fillType == FERT) and 3 or nil   -- WATER has no spray type
  p.sprayFillType = fillType
  p.sprayFillLevel = level
  p.usage = usage
  p.sprayVehicle = sprayVehicle
  p.sprayVehicleFillUnitIndex = sprayIdx
  p.lastChangedArea, p.lastTotalArea, p.isActive = 0, 0, false
end
function Sprayer.processSprayerArea(self, workArea, _dt)
  local p = self.spec_sprayer.workAreaParameters
  if p.sprayFillLevel <= 0 then return 0, 0 end
  local sx, _, sz = getWorldTranslation(workArea.start)
  local wx, _, wz = getWorldTranslation(workArea.width)
  local hx, _, hz = getWorldTranslation(workArea.height)
  local changed, total = FSDensityMapUtil.updateSprayArea(sx, sz, wx, wz, hx, hz, p.sprayType, 1)
  p.isActive = true
  p.lastChangedArea = p.lastChangedArea + changed
  p.lastTotalArea = p.lastTotalArea + total
  return changed, total
end
function Sprayer.onEndWorkAreaProcessing(self, _dt, _hasProcessed)
  if self.failEnd then self.failEnd = false; error("fault in the end chain") end
  local p = self.spec_sprayer.workAreaParameters
  if self.isServer and p.isActive and p.sprayVehicle ~= nil then
    p.sprayVehicle:addFillUnitFillLevel(1, p.sprayVehicleFillUnitIndex, -p.usage, p.sprayFillType, ToolType.UNDEFINED)
  end
end
local ORIG_START, ORIG_END, ORIG_SPRAY = Sprayer.onStartWorkAreaProcessing, Sprayer.onEndWorkAreaProcessing,
  FSDensityMapUtil.updateSprayArea

-- Type registration: the type holds its own copy of the function (SpecializationUtil.md:473).
local function makeType(name)
  return { name = name, functions = { processSprayerArea = Sprayer.processSprayerArea },
    eventListeners = { onStartWorkAreaProcessing = { Sprayer }, onEndWorkAreaProcessing = { Sprayer } } }
end
local SPRAYER_TYPE = makeType("sprayer")

-- A rectangle work area centred at (cx, cz): `w` metres along the boom (heading
-- `deg` from +x), `h` metres along the travel.
local function area(cx, cz, w, h, deg)
  local a = math.rad(deg or 0)
  local ux, uz = math.cos(a), math.sin(a)
  local vx, vz = -uz, ux
  local sx, sz = cx - ux * w / 2 - vx * h / 2, cz - uz * w / 2 - vz * h / 2
  return { start = { x = sx, z = sz }, width = { x = sx + ux * w, z = sz + uz * w },
           height = { x = sx + vx * h, z = sz + vz * h }, functionName = "processSprayerArea" }
end

-- Vehicle load: copy the type functions (Vehicle.md:3502), then each work area stores
-- self[functionName] (WorkArea.md:665).
local function loadVehicle(name, areas, o)
  o = o or {}
  local vtype = o.type or SPRAYER_TYPE
  local v = { name = name, configFileName = name .. ".xml", type = vtype, typeName = o.typeName or "sprayer", isServer = o.isServer ~= false,
    eventListeners = vtype.eventListeners, level = o.level or 1000, fillType = o.fillType or WATER,
    usage = o.usage or 10, ai = o.ai == true, lastSpeedReal = 3,
    spec_sprayer = { workAreaParameters = {} }, spec_workArea = { workAreas = {} } }
  for fname, f in pairs(vtype.functions) do v[fname] = f end
  function v:getSprayerFillUnitIndex() return 1 end
  function v:getFillUnitFillType(_) return self.fillType end
  function v:getFillUnitFillLevel(_) return self.level end
  function v:getSprayerUsage(_ft, _dt) return self.usage end
  function v:getIsAIActive() return self.ai end
  function v:getOwnerFarmId() return 1 end
  function v:addFillUnitFillLevel(_farm, _fu, delta)
    local new = math.max(0, self.level + delta)
    local applied = new - self.level
    self.level = new
    return applied
  end
  for _, wa in ipairs(areas) do
    wa.processingFunction = v[wa.functionName]
    table.insert(v.spec_workArea.workAreas, wa)
  end
  return v
end

-- One vehicle tick in the shape of WorkArea:onUpdateTick. Returns the tank drop.
local function tick(v, dt)
  local before = v.level
  SpecializationUtil.raiseEvent(v, "onStartWorkAreaProcessing", dt or 100, v.spec_workArea.workAreas)
  local hasProcessed = false
  for _, wa in ipairs(v.spec_workArea.workAreas) do
    if wa.active ~= false then
      local realArea = wa.processingFunction(v, wa, dt or 100)
      if type(realArea) ~= "number" then error("the stored pointer returned " .. tostring(realArea)) end
      hasProcessed = true
    end
  end
  SpecializationUtil.raiseEvent(v, "onEndWorkAreaProcessing", dt or 100, hasProcessed)
  return before - v.level
end

-- The NetworkSync bridge: counts dirty marks only while active, as the real one does.
CropStressNetworkSyncBridge = { active = true, dirty = 0 }
function CropStressNetworkSyncBridge.markFieldDirty()
  if CropStressNetworkSyncBridge.active then
    CropStressNetworkSyncBridge.dirty = CropStressNetworkSyncBridge.dirty + 1
  end
end
-- The hourly broadcast without NetworkSync sends this event with the field table.
CropStressMoistureInitEvent = { new = function(fieldData, stress) return { fieldData = fieldData, stress = stress } end }

g_currentMission = {
  time = 1000,
  environment = { currentHour = 2, currentMonotonicDay = 2, currentDay = 2, daysPerPeriod = 1 },
  missionInfo = { savegameDirectory = "sg", timeScale = 1, helperBuyFertilizer = false },
  getIsServer = function() return true end,
  getIsFieldWorkActive = function() return true end,
  getFruitPixelsToSqm = function() return 0.25 end,
}
fileExists = function() return false end

-- ---- the mod ---------------------------------------------------------------------------
local function newSoil()
  local s = SoilMoistureSystem.new({})
  s._cellSize = CS
  s.valueMap = nil
  s.providerMode = "ZONE"
  s.fieldData[1] = { fieldId = 1, moisture = 0.40, soilType = "loamy", irrigationGain = 0.0,
    cells = {}, cellCount = 0, cellSum = 0 }
  s._fieldVerts[1] = { vx = { 0, 200, 200, 0 }, vz = { 0, 0, 200, 200 }, n = 4 }
  return s
end

-- Record every accepted write at the public door.
local function spy(s)
  local rec = { writes = {} }
  local orig = s.applyWaterAtCell
  s.applyWaterAtCell = function(self, fid, x, z, g)
    local ok = orig(self, fid, x, z, g)
    if ok == true and type(g) == "number" then
      rec.writes[#rec.writes + 1] = { fid = fid, x = x, z = z, g = g,
        ck = math.floor(x / CS) .. "," .. math.floor(z / CS) }
    end
    return ok
  end
  function rec:reset() self.writes = {} end
  -- Total litres, litres per cell, number of cells.
  function rec:sum()
    local total, perCell, n = 0, {}, 0
    for _, w in ipairs(self.writes) do
      local L = w.g * CS * CS / (PER_L * FACTOR)
      total = total + L
      if perCell[w.ck] == nil then n = n + 1 end
      perCell[w.ck] = (perCell[w.ck] or 0) + L
    end
    return total, perCell, n
  end
  return rec
end

-- A manager with the real barrier, the real save handler and the real sprayer route.
local function newManager(soil)
  local m = setmetatable({}, CropStressManager)
  m.isInitialized = true
  m.debugMode = false
  m.soilSystem = soil
  m.stressModifier = { fieldStress = {}, getStress = function(self, fid) return self.fieldStress[fid] or 0 end }
  m.irrigationManager = { systems = {}, settled = {}, settleFittedSystem = function() end }
  m.sprayerIntegration = SprayerIntegration.new(m)
  m.irrigatorSectorIntegration = { initialize = function() end, delete = function() end }
  m.saveLoad = SaveLoadHandler.new(m)
  m.saveLoad:initialize()
  return m
end
local function barrier(m)
  local r = m:_restoreState()
  r.compactReady, r.fieldsReady, r.mapReady, r.settingsLoaded, r.absorptionFrozen = true, true, true, true, true
  local applied
  capture(function() applied = m:tryRestoreMissionWater() end)
  return applied
end

local function near(name, got, want, rel)
  T.ok(name, type(got) == "number" and math.abs(got - want) <= math.abs(want) * (rel or 0.01) + 1e-9,
    string.format("got %s, want %s", tostring(got), tostring(want)))
end

-- ---- the session ----------------------------------------------------------------------
local soil, rec, mgr
local SAVED, SAVED_TWO, CLASS_COPY, SPAWNED

group("S0 entry: saved vehicles load before the barrier", function()
  soil = newSoil()
  rec = spy(soil)
  mgr = newManager(soil)
  g_cropStressManager = mgr
  -- Saved vehicles: they load with the save, before the restore barrier.
  SAVED = loadVehicle("saved sprayer", { area(50, 55, 24, 2) })
  SAVED_TWO = loadVehicle("saved sprayer with two work areas", { area(44, 100, 12, 2), area(56, 100, 12, 2) })
  T.eq("S0 a tick before the barrier writes nothing", (function() tick(SAVED); return #rec.writes end)(), 0)
  SAVED.level = 1000
  T.eq("S0 the restore barrier runs", barrier(mgr), true)
  T.eq("S0 the barrier marks the mission water ready", mgr:isMissionWaterReady(), true)
  -- A vehicle bought after the barrier copies its type functions then.
  SPAWNED = loadVehicle("sprayer bought after the barrier", { area(150, 50, 24, 2) })
  -- A vehicle that copies the CLASS field as it is after the barrier, as if the engine
  -- read it: development's wrapper then runs (writes per work area at one point).
  CLASS_COPY = loadVehicle("sprayer that copies the class field", { area(44, 150, 12, 2), area(56, 150, 12, 2) })
  for _, wa in ipairs(CLASS_COPY.spec_workArea.workAreas) do wa.processingFunction = Sprayer.processSprayerArea end
end)

group("S1 a saved sprayer and a sprayer bought later both water the field", function()
  rec:reset()
  local drop = tick(SAVED)
  local total, _, n = rec:sum()
  T.eq("S1 the saved sprayer's tank drops 10 L (the engine's usage)", drop, 10)
  near("S1 saved sprayer: written = tank drop (10 L)", total, 10)
  T.ok("S1 saved sprayer: the 24 m boom waters 4 cells (x 38..62)", n == 4, "cells " .. n)
  rec:reset()
  drop = tick(SPAWNED)
  total = rec:sum()
  near("S1 sprayer bought later: written = tank drop (10 L)", total, drop)
  T.ok("S1 sprayer bought later: it wrote", total > 0)
  rec:reset()
  tick(SAVED); tick(SAVED)
  near("S1 two more ticks of the saved sprayer: 20 L", (rec:sum()), 20)
end)

group("S2 two work areas: the tick's water once, over both", function()
  rec:reset()
  local drop = tick(SAVED_TWO)
  local total, perCell, n = rec:sum()
  near("S2 written = tank drop (10 L, not 20)", total, drop)
  T.eq("S2 the tank drop is the engine's usage", drop, 10)
  -- x 38..62 on z 99..101: cells x 3, 4, 5, 6 at z 9 and z 10 (the band crosses z = 100).
  T.ok("S2 the cells under the whole boom get water (8 cells)", n == 8, "cells " .. n)
  near("S2 cell 3,9 (x 38..40, z 99..100): 2 m2 of 48 = 0.4167 L", perCell["3,9"] or 0, 10 * 2 / 48)
  near("S2 cell 4,10 (x 40..50, z 100..101): 10 m2 of 48 = 2.0833 L", perCell["4,10"] or 0, 10 * 10 / 48)
  rec:reset()
  drop = tick(CLASS_COPY)
  total, _, n = rec:sum()
  near("S2 a vehicle that copies the class field: written = tank drop (10 L)", total, drop)
  T.ok("S2 a vehicle that copies the class field: 8 cells, not 2", n == 8, "cells " .. n)
end)

group("S3 one work area across two cells", function()
  local v = loadVehicle("sprayer across two cells", { area(110, 55, 10, 2) })
  rec:reset()
  tick(v)
  local total, perCell, n = rec:sum()
  near("S3 written = 10 L", total, 10)
  T.eq("S3 two cells", n, 2)
  near("S3 cell 10,5 (x 105..110) gets half: 5 L", perCell["10,5"] or 0, 5)
  near("S3 cell 11,5 (x 110..115) gets half: 5 L", perCell["11,5"] or 0, 5)
end)

group("S4 a footprint half outside the field outline, in the same farmland", function()
  local v = loadVehicle("sprayer on the field edge", { area(200, 120, 20, 2) })
  rec:reset()
  local drop = tick(v)
  T.eq("S4 the tank pays the whole usage (the engine drains it)", drop, 10)
  near("S4 half the water lands on the field: 5 L", (rec:sum()), 5)
  local outside = 0
  for _, w in ipairs(rec.writes) do if w.x >= 200 then outside = outside + 1 end end
  T.eq("S4 no write outside the outline", outside, 0)
end)

group("S5 a 24 m x 0.2 m footprint turned 30 degrees", function()
  local v = loadVehicle("thin turned boom", { area(100, 160, 24, 0.2, 30) })
  rec:reset()
  tick(v)
  local total, perCell = rec:sum()
  near("S5 all its water lands (10 L, none lost between samples)", total, 10)
  -- Reference: fine sampling of the same strip, independent of the mod's sampler.
  local wa = v.spec_workArea.workAreas[1]
  local s, w, h = wa.start, wa.width, wa.height
  local ref, N, M = {}, 2400, 20
  for i = 0, N - 1 do for j = 0, M - 1 do
    local a, b = (i + 0.5) / N, (j + 0.5) / M
    local x = s.x + a * (w.x - s.x) + b * (h.x - s.x)
    local z = s.z + a * (w.z - s.z) + b * (h.z - s.z)
    local k = math.floor(x / CS) .. "," .. math.floor(z / CS)
    ref[k] = (ref[k] or 0) + 10 / (N * M)
  end end
  -- The helper samples every 1 m along the strip (24 samples), so a cell can differ
  -- from the fine reference by at most one sample's share: 10 / 24 L.
  local worst, keys, missed = 0, {}, 0
  for k in pairs(ref) do keys[k] = true end
  for k in pairs(perCell) do keys[k] = true end
  for k in pairs(keys) do
    worst = math.max(worst, math.abs((ref[k] or 0) - (perCell[k] or 0)))
    if (ref[k] or 0) > 10 / 24 and (perCell[k] or 0) == 0 then missed = missed + 1 end
  end
  T.ok("S5 each cell is within one sample's share (0.417 L) of a fine reference",
    worst <= 10 / 24 + 1e-9, string.format("worst %.3f L", worst))
  T.eq("S5 no cell with more than one sample's share of the strip is missed", missed, 0)
end)

group("S5b a 24 m x 0.2 m footprint along x, between two 1 m sample lines", function()
  -- z 140.55..140.75: a world-aligned 1 m grid (points at z .5) has no point in it.
  local v = loadVehicle("thin straight boom", { area(100, 140.65, 24, 0.2) })
  rec:reset()
  tick(v)
  local total, _, n = rec:sum()
  near("S5b all its water lands (10 L)", total, 10)
  T.eq("S5b it waters the 4 cells under it (x 88..112)", n, 4)
end)

group("S6 a tank with 3 L left and a usage of 10 L", function()
  local v = loadVehicle("nearly empty sprayer", { area(60, 20, 24, 2) }, { level = 3 })
  rec:reset()
  local drop = tick(v)
  T.eq("S6 the tank drops 3 L", drop, 3)
  near("S6 written = 3 L", (rec:sum()), 3)
  rec:reset()
  tick(v)
  T.eq("S6 an empty tank writes nothing", #rec.writes, 0)
end)

group("S7 a RealisticWeather-shaped overwrite with a usage cut", function()
  -- RealisticWeather overwrites processSprayerArea (its wrapper calls the original and
  -- credits its own grid) and cuts WATER usage to 0.14 times.
  local RW_TYPE = makeType("rwSprayer")
  local rwCalls = 0
  local inner = RW_TYPE.functions.processSprayerArea
  RW_TYPE.functions.processSprayerArea = function(self, workArea, dt)
    local a, b = inner(self, workArea, dt)
    rwCalls = rwCalls + 1
    return a, b
  end
  local v = loadVehicle("sprayer under RealisticWeather", { area(80, 80, 24, 2) }, { type = RW_TYPE, usage = 10 * 0.14 })
  rec:reset()
  local drop = tick(v)
  T.eq("S7 RealisticWeather's wrapper ran", rwCalls, 1)
  near("S7 the tank drops 1.4 L", drop, 1.4)
  near("S7 written = tank drop (1.4 L)", (rec:sum()), drop)
end)

group("S8 a processing function that never calls updateSprayArea", function()
  local NOPAINT = makeType("noPaint")
  NOPAINT.functions.processSprayerArea = function(self, _workArea, _dt)
    self.spec_sprayer.workAreaParameters.isActive = true   -- the tank still drains
    return 1, 1
  end
  local v = loadVehicle("sprayer that paints nothing", { area(120, 120, 24, 2) }, { type = NOPAINT })
  rec:reset()
  local n0 = #printed
  local drop1, drop2
  capture(function() drop1 = tick(v); drop2 = tick(v) end)
  T.eq("S8 the tank drains (10 L each tick)", drop1 + drop2, 20)
  T.eq("S8 nothing is written", #rec.writes, 0)
  local lines = 0
  for i = n0 + 1, #printed do
    if printed[i]:find("SprayerIntegration", 1, true) and printed[i]:find("sprayer that paints nothing", 1, true) then
      lines = lines + 1
    end
  end
  T.eq("S8 one log line for the vehicle, over two ticks", lines, 1)
end)

group("S9 an error inside a processing function, then another sprayer's tick", function()
  local v = loadVehicle("sprayer whose second work area fails", { area(30, 180, 12, 2), area(42, 180, 12, 2) })
  local wa2 = v.spec_workArea.workAreas[2]
  local inner = wa2.processingFunction
  v.failNext = true
  wa2.processingFunction = function(self, workArea, dt)
    local a, b = inner(self, workArea, dt)
    if self.failNext then self.failNext = false; error("engine fault in a work area") end
    return a, b
  end
  local fert = loadVehicle("fertilizer sprayer", { area(150, 150, 24, 2) }, { fillType = FERT })
  rec:reset()
  local ok, err = pcall(tick, v)
  T.ok("S9 the error goes on to the caller", not ok and tostring(err):find("engine fault", 1, true) ~= nil, tostring(err))
  -- The next sprayer's start closes the context the error left open.
  SpecializationUtil.raiseEvent(fert, "onStartWorkAreaProcessing", 100, fert.spec_workArea.workAreas)
  T.ok("S9 the fertilizer sprayer's start closes the open context", mgr.sprayerIntegration._ctx == nil)
  fert.spec_workArea.workAreas[1].processingFunction(fert, fert.spec_workArea.workAreas[1], 100)
  SpecializationUtil.raiseEvent(fert, "onEndWorkAreaProcessing", 100, true)
  T.eq("S9 the fertilizer tick writes no water", #rec.writes, 0)
  rec:reset()
  local drop = tick(v)
  local total, perCell = rec:sum()
  near("S9 the next tick of the failed sprayer: written = tank drop", total, drop)
  local far = 0
  for k in pairs(perCell) do if k:find("^1[3-6],") then far = far + 1 end end
  T.eq("S9 no water where the fertilizer sprayer worked", far, 0)
end)

group("S10 AI with buy mode on: the drain is the engine's usage", function()
  local v = loadVehicle("AI sprayer", { area(170, 100, 24, 2) }, { ai = true })
  g_currentMission.missionInfo.helperBuyFertilizer = true
  rec:reset()
  local drop = tick(v)
  g_currentMission.missionInfo.helperBuyFertilizer = false
  T.eq("S10 the tank drains the engine's usage (10 L)", drop, 10)
  near("S10 written = 10 L", (rec:sum()), 10)
  local c = loadVehicle("AI sprayer that copies the class field", { area(170, 140, 24, 2) }, { ai = true })
  c.spec_workArea.workAreas[1].processingFunction = Sprayer.processSprayerArea
  g_currentMission.missionInfo.helperBuyFertilizer = true
  rec:reset()
  drop = tick(c)
  g_currentMission.missionInfo.helperBuyFertilizer = false
  T.eq("S10 class-copy AI sprayer: the tank drains the engine's usage (10 L)", drop, 10)
  near("S10 class-copy AI sprayer: written = 10 L", (rec:sum()), 10)
end)

group("S11 the Rainstar, a client, a fertilizer sprayer, no drop, a closed work area", function()
  local r = loadVehicle("Rainstar", { area(60, 60, 24, 2) }, { typeName = RAIN_TYPE })
  rec:reset()
  tick(r)
  T.eq("S11 a Rainstar type: no write from the sprayer path", #rec.writes, 0)
  local c = loadVehicle("client sprayer", { area(60, 60, 24, 2) }, { isServer = false })
  rec:reset()
  tick(c)
  T.eq("S11 a client: no write", #rec.writes, 0)
  SpecializationUtil.raiseEvent(c, "onStartWorkAreaProcessing", 100, c.spec_workArea.workAreas)
  T.ok("S11 a client opens no context (no work on clients)", mgr.sprayerIntegration._ctx == nil)
  SpecializationUtil.raiseEvent(c, "onEndWorkAreaProcessing", 100, false)
  local f = loadVehicle("fertilizer sprayer 2", { area(60, 60, 24, 2) }, { fillType = FERT })
  rec:reset()
  tick(f)
  T.eq("S11 fertilizer: no water written", #rec.writes, 0)
  local z = loadVehicle("sprayer with no tank drop", { area(60, 60, 24, 2) }, { usage = 0 })
  rec:reset()
  tick(z)
  T.eq("S11 footprints with a tank drop of 0: nothing written", #rec.writes, 0)
  -- The engine did not process the second work area (no land access): the water
  -- spreads over the first only.
  local g = loadVehicle("sprayer with one closed work area", { area(60, 35, 12, 2), area(120, 35, 12, 2) })
  g.spec_workArea.workAreas[2].active = false
  rec:reset()
  tick(g)
  local total, perCell = rec:sum()
  near("S11 one work area not processed: all 10 L on the processed one", total, 10)
  near("S11 cell 5,3 (x 54..60): 6 m wide of 12 = 5 L", perCell["5,3"] or 0, 5)
  T.eq("S11 no water under the closed work area (x 114..126)", (perCell["11,3"] or 0) + (perCell["12,3"] or 0), 0)
end)

group("S12 NetworkSync: one dirty mark per tick with water; without it the broadcast carries it", function()
  CropStressNetworkSyncBridge.active = true
  CropStressNetworkSyncBridge.dirty = 0
  tick(SAVED_TWO)
  T.eq("S12 one dirty mark for a tick with water (two work areas)", CropStressNetworkSyncBridge.dirty, 1)
  local out = loadVehicle("sprayer off the field", { area(250, 250, 24, 2) })
  CropStressNetworkSyncBridge.dirty = 0
  tick(out)
  T.eq("S12 no dirty mark for a tick that watered nothing", CropStressNetworkSyncBridge.dirty, 0)
  CropStressNetworkSyncBridge.active = false
  local before = soil:getMoisture(1)
  local sent
  g_server = { broadcastEvent = function(_, ev) sent = ev end }
  for _ = 1, 20 do tick(SAVED) end
  capture(function() mgr:pushMoistureToClients() end)
  g_server = nil
  T.ok("S12 without NetworkSync the hourly broadcast carries the higher field value",
    sent ~= nil and sent.fieldData ~= nil and sent.fieldData[1] ~= nil and sent.fieldData[1].moisture > before,
    string.format("before %s sent %s", tostring(before), tostring(sent and sent.fieldData and sent.fieldData[1] and sent.fieldData[1].moisture)))
  CropStressNetworkSyncBridge.active = true
end)

group("S13 an error in the end chain", function()
  -- The engine's end function (under the SCS wrapper) raises one time.
  local v = loadVehicle("sprayer with a failing end", { area(90, 20, 24, 2) })
  v.failEnd = true
  rec:reset()
  local ok, err = pcall(tick, v)
  T.ok("S13 the error goes on to the caller", not ok and tostring(err):find("fault in the end chain", 1, true) ~= nil, tostring(err))
  T.eq("S13 nothing written for the failed tick", #rec.writes, 0)
  T.ok("S13 the context is closed", mgr.sprayerIntegration._ctx == nil)
  rec:reset()
  local drop = tick(v)
  near("S13 the next tick writes its water (the re-entry flag was cleared)", (rec:sum()), drop)
  T.ok("S13 and it wrote", drop > 0 and #rec.writes > 0)
end)

group("S14 a second barrier in one session", function()
  -- Exit to the menu: the manager is deleted. Load again: a new manager, a new barrier.
  capture(function() mgr.sprayerIntegration:delete() end)
  T.ok("S14 delete puts back the engine's functions",
    Sprayer.onStartWorkAreaProcessing == ORIG_START and Sprayer.onEndWorkAreaProcessing == ORIG_END
    and FSDensityMapUtil.updateSprayArea == ORIG_SPRAY)
  rec:reset()
  tick(SAVED)
  T.eq("S14 after delete: nothing written", #rec.writes, 0)
  mgr = newManager(soil)
  g_cropStressManager = mgr
  barrier(mgr)
  rec:reset()
  local drop = tick(SAVED)
  near("S14 after the second barrier: written = tank drop, once", (rec:sum()), drop)
  T.ok("S14 and it wrote", #rec.writes > 0)
end)

group("S15 two live SCS layers in one chain write once", function()
  -- A second manager whose route installs while the first is still live (the mod
  -- scripts loaded again without a delete): two SCS layers in the chain.
  local m2 = newManager(soil)
  barrier(m2)
  rec:reset()
  local drop = tick(SAVED)
  near("S15 two live layers: written = tank drop, once (not twice)", (rec:sum()), drop)
  -- The outer layer is not ready, the inner one is: the inner one writes.
  m2._restore.ready = false
  rec:reset()
  drop = tick(SAVED)
  near("S15 outer layer not ready, inner ready: written = tank drop", (rec:sum()), drop)
  T.ok("S15 and it wrote", #rec.writes > 0)
  -- Neither layer is ready: nothing is written.
  mgr._restore.ready = false
  rec:reset()
  tick(SAVED)
  T.eq("S15 no layer ready: nothing written", #rec.writes, 0)
  mgr._restore.ready = true
  m2._restore.ready = true
  capture(function() m2.sprayerIntegration:delete() end)
  rec:reset()
  drop = tick(SAVED)
  near("S15 the top layer deleted: the other still writes once", (rec:sum()), drop)
end)

group("S16 a foreign wrapper that puts back its original (Soil Fertilizer's unload)", function()
  -- Session state now: one SCS layer (mgr) on the engine functions.
  capture(function() mgr.sprayerIntegration:delete() end)
  -- Session 1: the other mod wraps first, SCS installs at its barrier on top.
  local function sfInstall()
    local captured = Sprayer.onEndWorkAreaProcessing
    Sprayer.onEndWorkAreaProcessing = function(self, ...) return captured(self, ...) end
    return function() Sprayer.onEndWorkAreaProcessing = captured end
  end
  local sfUnload = sfInstall()
  mgr = newManager(soil)
  barrier(mgr)
  rec:reset()
  local drop = tick(SAVED)
  near("S16 session 1 with the other mod under SCS: written = tank drop", (rec:sum()), drop)
  -- Exit: the other mod unloads first and puts back its original (SCS is cut out),
  -- then SCS deletes.
  sfUnload()
  capture(function() mgr.sprayerIntegration:delete() end)
  -- Session 2: the other mod wraps again, SCS installs again.
  sfUnload = sfInstall()
  mgr = newManager(soil)
  barrier(mgr)
  rec:reset()
  drop = tick(SAVED)
  near("S16 session 2: written = tank drop", (rec:sum()), drop)
  T.ok("S16 session 2 wrote", #rec.writes > 0)
  -- Exit the other way round: SCS first, then the other mod.
  capture(function() mgr.sprayerIntegration:delete() end)
  sfUnload()
  T.ok("S16 both unloaded: the engine's end function is back", Sprayer.onEndWorkAreaProcessing == ORIG_END)
  sfUnload = sfInstall()
  mgr = newManager(soil)
  barrier(mgr)
  rec:reset()
  drop = tick(SAVED)
  near("S16 session 3: written = tank drop", (rec:sum()), drop)
  T.ok("S16 session 3 wrote", #rec.writes > 0)
end)

group("S17 another mod wrapped on top of SCS: delete makes the SCS wrappers pass through", function()
  -- Another mod wraps all three functions after the SCS barrier, so SCS is not on top.
  local saved = { Sprayer.onStartWorkAreaProcessing, Sprayer.onEndWorkAreaProcessing, FSDensityMapUtil.updateSprayArea }
  local s0, e0, p0 = saved[1], saved[2], saved[3]
  Sprayer.onStartWorkAreaProcessing = function(self, ...) return s0(self, ...) end
  Sprayer.onEndWorkAreaProcessing = function(self, ...) return e0(self, ...) end
  FSDensityMapUtil.updateSprayArea = function(...) return p0(...) end
  capture(function() mgr.sprayerIntegration:delete() end)
  rec:reset()
  local drop = tick(SAVED)
  T.eq("S17 the tank still drains (the engine runs under the passing wrappers)", drop, 10)
  T.eq("S17 the deleted SCS layer writes nothing", #rec.writes, 0)
  mgr = newManager(soil)
  barrier(mgr)
  rec:reset()
  drop = tick(SAVED)
  near("S17 a new SCS layer on top: written = tank drop, once", (rec:sum()), drop)
  T.ok("S17 and it wrote", #rec.writes > 0)
end)

group("S18 a sprayer that draws from a front tank", function()
  local tank = { level = 500, fillType = WATER }
  function tank:getFillUnitFillLevel(_) return self.level end
  function tank:getFillUnitFillType(_) return self.fillType end
  function tank:addFillUnitFillLevel(_farm, _fu, delta)
    local new = math.max(0, self.level + delta); local d = new - self.level; self.level = new; return d
  end
  local v = loadVehicle("sprayer with a front tank", { area(140, 80, 24, 2) }, { level = 0 })
  v.source = tank
  rec:reset()
  local own = tick(v)
  T.eq("S18 the sprayer's own unit stays empty", own, 0)
  T.eq("S18 the front tank drops 10 L", 500 - tank.level, 10)
  near("S18 written = the front tank's drop (10 L)", (rec:sum()), 10)
end)

group("S19 an error in SCS's own work does not stop the engine's sprayer tick", function()
  local v = loadVehicle("sprayer over a broken soil store", { area(160, 30, 24, 2) })
  local realSpread = soil.spreadLitres
  soil.spreadLitres = function() error("soil store fault") end
  local n0 = #printed
  local ok1, ok2, d1, d2
  capture(function()
    ok1, d1 = pcall(tick, v)
    ok2, d2 = pcall(tick, v)
  end)
  soil.spreadLitres = realSpread
  T.ok("S19 a fault in the spread step does not reach the engine", ok1 and ok2, tostring(d1) .. " " .. tostring(d2))
  T.eq("S19 the engine's end chain still drained the tank (2 x 10 L)", (ok1 and d1 or 0) + (ok2 and d2 or 0), 20)
  local lines = 0
  for i = n0 + 1, #printed do
    if printed[i]:find("SprayerIntegration", 1, true) and printed[i]:find("failed", 1, true) then lines = lines + 1 end
  end
  T.eq("S19 one log line for the spread fault, over two ticks", lines, 1)
  -- A fault while the context opens (the readiness read throws).
  local realReady = mgr.isMissionWaterReady
  mgr.isMissionWaterReady = function() error("manager fault") end
  local ok3, d3
  local n1 = #printed
  capture(function() ok3, d3 = pcall(tick, v) end)
  mgr.isMissionWaterReady = realReady
  T.ok("S19 a fault while the context opens does not reach the engine", ok3, tostring(d3))
  T.eq("S19 that tick still drains the tank", ok3 and d3 or 0, 10)
  local opens = 0
  for i = n1 + 1, #printed do
    if printed[i]:find("SprayerIntegration: open failed", 1, true) then opens = opens + 1 end
  end
  T.eq("S19 a fault of another kind is logged too (one line)", opens, 1)
  rec:reset()
  local drop = tick(v)
  near("S19 after the faults: written = tank drop", (rec:sum()), drop)
  T.ok("S19 and it wrote", #rec.writes > 0)
end)
