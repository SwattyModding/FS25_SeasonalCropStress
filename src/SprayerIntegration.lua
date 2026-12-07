-- ============================================================
-- SprayerIntegration.lua
-- SCS-T6: water from a vehicle sprayer reaches the soil.
--
-- A sprayer with WATER in its tank waters the ground it sprays. Each vehicle tick,
-- the litres that leave the tank spread evenly over the work areas the engine
-- processed in that tick (SoilMoistureSystem:spreadLitres): each moisture cell gets
-- the litres that land on the field part of its ground, over the cell area.
--
-- Why three class-level wraps, and not a wrap of processSprayerArea:
--   The engine copies Sprayer.processSprayerArea into each vehicle type, each
--   vehicle copies the type functions when it loads, and each work area keeps its
--   own pointer (workArea.processingFunction). A wrap of the class field after the
--   types are made reaches no vehicle. The work-area events are different:
--   SpecializationUtil.raiseEvent reads spec[eventName] on the Sprayer table at call
--   time, and processSprayerArea reads FSDensityMapUtil.updateSprayArea at call
--   time. So these wraps reach saved vehicles and vehicles bought later, whenever
--   they are installed.
--   (1) Sprayer.onStartWorkAreaProcessing: close a context an error left open, then
--       open one for this vehicle tick when the sprayer sprays WATER (server only).
--   (2) FSDensityMapUtil.updateSprayArea: while a context is open, keep the three
--       corners the engine paints as one parallelogram footprint.
--   (3) Sprayer.onEndWorkAreaProcessing: the engine drains `usage` from the tank
--       here. Read the tank before and after; the drop is the litres of the tick.
--       Spread them over the footprints, close the context.
-- The water follows the engine's paint, so it follows the engine's land gate.
--
-- Install: once for each restore barrier (CropStressManager:tryRestoreMissionWater).
-- delete puts back the function that was under each SCS wrapper while that wrapper
-- is still on top, else makes the wrapper pass through. A tick writes one time only,
-- also with two SCS layers in one chain (a re-entry flag on the vehicle; a tick that
-- an error stopped has it cleared at the vehicle's next start). An error in SCS's own
-- work is caught and logged once for each kind; the engine's sprayer tick goes on.
-- Server only. Nothing here is saved. A tick that waters a field marks the field
-- map dirty for NetworkSync (markFieldDirty).
--
-- Limit: the drop is measured around the whole end chain under the SCS wrapper. A
-- mod that wraps onEndWorkAreaProcessing below SCS and fills or drains that tank
-- in its wrapper changes the litres counted.
-- ============================================================

SprayerIntegration = SprayerIntegration or {}
SprayerIntegration.__index = SprayerIntegration

-- How much 1 litre of water over 1 m2 adds to the 0-1 moisture fraction.
-- 1 mm of water = 1 litre per m2, and 1 mm = 0.0024 moisture fraction (rain balance).
SprayerIntegration.MOISTURE_PER_LITER_PER_SQM = 0.0024
-- Water from a sprayer counts 5 times (#56, v1.0.5.0: "5x scaled effectiveness").
-- The Rainstar (IrrigatorSectorIntegration) uses the factor above as is.
SprayerIntegration.SPRAYER_WATER_FACTOR = 5.0
-- Sample spacing cap (metres) for spreadLitres; the step is also at most half a cell.
SprayerIntegration.MAX_STEP_M = 1.0
-- Re-entry flag on the vehicle: set while a ready SCS layer measures the end chain.
SprayerIntegration.BUSY_KEY = "scsSprayerWaterBusy"

--- Run SCS's own work in a pcall, so that an SCS error cannot stop the engine's
--- sprayer tick. The first error of each kind is logged; that water is not counted.
function SprayerIntegration:_guard(what, fn, ...)
    local ok, res = pcall(fn, ...)
    if ok then return res end
    if not self._errorLogged[what] then
        self._errorLogged[what] = true
        print(string.format("[CropStress] SprayerIntegration: %s failed (%s); that sprayer water is not counted",
            what, tostring(res)))
    end
    return nil
end

function SprayerIntegration.new(manager)
    local self = setmetatable({}, SprayerIntegration)
    self.manager = manager
    self.isInitialized = false
    self._hooks = nil   -- this install's wrappers and the functions under them
    self._ctx = nil     -- the open context: { vehicle, footprints }
    self._waterFillType = nil
    -- vehicle -> true: the tank-drop-with-no-footprint line was logged for it.
    self._noFootprintLogged = setmetatable({}, { __mode = "k" })
    -- kind of error -> true: the first error of that kind was logged.
    self._errorLogged = {}
    return self
end

--- The WATER fill type index (cached).
function SprayerIntegration:_waterIndex()
    if self._waterFillType == nil and g_fillTypeManager ~= nil then
        self._waterFillType = g_fillTypeManager:getFillTypeIndexByName("WATER")
    end
    return self._waterFillType
end

--- True when this install may write: it is live, the soil system can spread
--- litres and the mission water is restored.
function SprayerIntegration:_isReady()
    local h = self._hooks
    if h == nil or not h.live then return false end
    local m = self.manager
    if m == nil or m.soilSystem == nil or type(m.soilSystem.spreadLitres) ~= "function" then
        return false
    end
    if type(m.isMissionWaterReady) == "function" and not m:isMissionWaterReady() then
        return false
    end
    return true
end

--- Open a context for this vehicle tick when the vehicle sprays WATER on the server.
function SprayerIntegration:_openContext(vehicle)
    if not vehicle.isServer or not self:_isReady() then return end
    local spec = vehicle.spec_sprayer
    local p = spec ~= nil and spec.workAreaParameters or nil
    local water = self:_waterIndex()
    if p == nil or water == nil or p.sprayFillType ~= water then return end
    if IrrigatorSectorIntegration ~= nil and type(IrrigatorSectorIntegration.matchesType) == "function"
            and IrrigatorSectorIntegration.matchesType(vehicle.typeName) then
        -- The Rainstar's water is counted by IrrigatorSectorIntegration (its sector).
        return
    end
    self._ctx = { vehicle = vehicle, footprints = {} }
end

local function readLevel(tank, fillUnitIndex)
    if tank == nil or fillUnitIndex == nil or type(tank.getFillUnitFillLevel) ~= "function" then
        return nil
    end
    local level = tank:getFillUnitFillLevel(fillUnitIndex)
    if type(level) ~= "number" or level ~= level then return nil end
    return level
end

--- Spread the litres of one tick over its footprints.
function SprayerIntegration:_spread(vehicle, footprints, litres)
    if not (litres > 0) then return end
    if #footprints == 0 then
        -- The tank drained, but no work area reached the engine's paint call (a
        -- processSprayerArea that does not call updateSprayArea). Write nothing.
        if not self._noFootprintLogged[vehicle] then
            self._noFootprintLogged[vehicle] = true
            print(string.format(
                "[CropStress] SprayerIntegration: %s drained %.1f L of WATER with no sprayed area; that water is not counted",
                tostring(vehicle.configFileName or vehicle.typeName or "a sprayer"), litres))
        end
        return
    end
    local soil = self.manager.soilSystem
    local fp1 = footprints[1]
    local grain = type(soil.getWaterGrainAt) == "function" and soil:getWaterGrainAt(fp1.x0, fp1.z0) or nil
    local step = math.min(SprayerIntegration.MAX_STEP_M, (grain or 10) * 0.5)
    local perLitre = SprayerIntegration.MOISTURE_PER_LITER_PER_SQM * SprayerIntegration.SPRAYER_WATER_FACTOR
    local watered, written = soil:spreadLitres(footprints, litres, step, perLitre)
    local any = next(watered) ~= nil
    -- One dirty mark per tick with water: the sync bridge batches at 1 Hz.
    if any and CropStressNetworkSyncBridge ~= nil
            and type(CropStressNetworkSyncBridge.markFieldDirty) == "function" then
        CropStressNetworkSyncBridge.markFieldDirty()
    end
    if self.manager.debugMode then
        print(string.format(
            "[CropStress] Sprayer water: %.2f L over %d work area(s), %.2f L accepted on fields (x%.0f)",
            litres, #footprints, written or 0, SprayerIntegration.SPRAYER_WATER_FACTOR))
    end
end

function SprayerIntegration:initialize()
    if self.isInitialized then return end
    if Sprayer == nil or type(Sprayer.onStartWorkAreaProcessing) ~= "function"
            or type(Sprayer.onEndWorkAreaProcessing) ~= "function"
            or FSDensityMapUtil == nil or type(FSDensityMapUtil.updateSprayArea) ~= "function" then
        print("[CropStress] SprayerIntegration: sprayer functions not found; sprayer water is not counted")
        return
    end

    local integ = self
    local busy = SprayerIntegration.BUSY_KEY
    local h = { live = true }
    h.origStart = Sprayer.onStartWorkAreaProcessing
    h.origEnd = Sprayer.onEndWorkAreaProcessing
    h.origSpray = FSDensityMapUtil.updateSprayArea

    h.start = function(vehicle, ...)
        if not h.live then return h.origStart(vehicle, ...) end
        -- A tick that an error stopped never reached its end: close its context.
        integ._ctx = nil
        vehicle[busy] = nil
        h.origStart(vehicle, ...)
        integ:_guard("open", integ._openContext, integ, vehicle)
    end

    h.spray = function(sx, sz, wx, wz, hx, hz, ...)
        local ctx = h.live and integ._ctx or nil
        if ctx ~= nil then
            local fps = ctx.footprints
            fps[#fps + 1] = { kind = "parallelogram", x0 = sx, z0 = sz, x1 = wx, z1 = wz, x2 = hx, z2 = hz }
        end
        return h.origSpray(sx, sz, wx, wz, hx, hz, ...)
    end

    h.finish = function(vehicle, ...)
        if not h.live then return h.origEnd(vehicle, ...) end
        local ctx = integ._ctx
        integ._ctx = nil
        if ctx == nil or ctx.vehicle ~= vehicle or vehicle[busy]
                or integ:_guard("ready check", integ._isReady, integ) ~= true then
            return h.origEnd(vehicle, ...)
        end
        local p = vehicle.spec_sprayer ~= nil and vehicle.spec_sprayer.workAreaParameters or nil
        local tank = p ~= nil and p.sprayVehicle or nil
        local fillUnitIndex = p ~= nil and p.sprayVehicleFillUnitIndex or nil
        local before = integ:_guard("tank read", readLevel, tank, fillUnitIndex)
        -- No pcall here, so an error below keeps its own stack. It leaves the flag
        -- set until this vehicle's next start clears it.
        vehicle[busy] = true
        h.origEnd(vehicle, ...)
        vehicle[busy] = nil
        local after = integ:_guard("tank read", readLevel, tank, fillUnitIndex)
        if before ~= nil and after ~= nil then
            integ:_guard("spread", integ._spread, integ, vehicle, ctx.footprints, math.max(0, before - after))
        end
    end

    Sprayer.onStartWorkAreaProcessing = h.start
    Sprayer.onEndWorkAreaProcessing = h.finish
    FSDensityMapUtil.updateSprayArea = h.spray
    self._hooks = h
    self.isInitialized = true
    print("[CropStress] SprayerIntegration: sprayer water hooks installed")
end

function SprayerIntegration:delete()
    local h = self._hooks
    if h ~= nil then
        h.live = false
        -- Put back what was under each wrapper while it is still on top. A wrapper
        -- that another mod wrapped again stays in its chain and passes through.
        if Sprayer ~= nil then
            if Sprayer.onStartWorkAreaProcessing == h.start then Sprayer.onStartWorkAreaProcessing = h.origStart end
            if Sprayer.onEndWorkAreaProcessing == h.finish then Sprayer.onEndWorkAreaProcessing = h.origEnd end
        end
        if FSDensityMapUtil ~= nil and FSDensityMapUtil.updateSprayArea == h.spray then
            FSDensityMapUtil.updateSprayArea = h.origSpray
        end
    end
    self._hooks = nil
    self._ctx = nil
    self.isInitialized = false
end
