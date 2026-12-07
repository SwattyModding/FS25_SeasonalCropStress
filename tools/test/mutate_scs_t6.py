#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS-T6: water from a vehicle sprayer reaches the soil: does the bar catch the wrong fixes?

29 mutants, each a plausible wrong version, and each must send SCS-T6-sprayer_water_spec_test.lua RED:

  M1  class-only install: the wraps on Sprayer.processSprayerArea (development's hook point)       S1 saved and bought sprayers write nothing
  M2  the litres of the tick written for each work area                                            S2 written 20 L for 10 L
  M3  litres = usage, not the tank drop                                                            S6 3 L left: 10 L written
  M4  the area in pixels (4 per m2) taken as m2                                                    every total (a quarter)
  M5  a world-aligned sampling grid over the footprint's box                                       S5 the thin turned boom loses its water
  M6  the AI buy-mode usage injection kept                                                         S10 the AI tank drains 0.9 L, not 10 L
  M7  a hooked-once flag on the Sprayer class                                                      S14 the second barrier writes nothing
  M8  the full litres to the cell under the start corner                                           S1 one cell, not 4; S2 per-cell shares
  M9  no stale-context close at start                                                              S9 the error's context stays open
  M10  the x5 dropped (against decision T6-D1)                                                     every total (a fifth)
  M11  the x5 put into the shared constant (also on the Rainstar)                                  every total; the Rainstar bar
  M12  no re-entry flag check                                                                      S15 two live layers write twice
  M13  the re-entry flag not cleared at the vehicle's next start (left set by an end-chain error)  S13 the next tick writes nothing
  M14  the re-entry flag set only after the end chain (it never covers an inner layer)             S15 two live layers write twice
  M15  a layer whose manager is not ready writes                                                   S15 no layer ready: water written
  M16  delete does not put back the engine functions                                               S14 delete puts back
  M17  delete leaves a wrapper that is not on top live (neither flag nor hooks dropped)            S17 the deleted layer writes
  M18  the Rainstar not skipped                                                                    S11 Rainstar writes from the sprayer path
  M19  a client writes (no server check)                                                           S11 client writes
  M20  a dirty mark also when no field took water                                                  S12 dirty mark off the field
  M21  the no-footprint line on every tick                                                         S8 two lines
  M22  the step not capped at 1 m (half a cell only)                                               S2 per-cell shares and cell count
  M23  the tank read on the sprayer, not on sprayVehicle                                           S18 the front tank's water not counted
  M24  any fill type counted, not only WATER                                                       S11 fertilizer writes water
  M25  the context opened before the engine sets the fill type                                     S1 the bought sprayer's first tick writes nothing
  M26  the far corner stored as the height corner                                                  S2 per-cell shares
  M27  the context closed only at the start (not at the end)                                       S13 the context is closed
  M28  no guard around the spread step                                                             S19 a spread fault reaches the engine
  M29  no guard around the context open                                                            S19 an open fault reaches the engine

M1 to M11 are the fix brief's list (criterion 1; M10 and M11 are the x5 dropped and the
x5 put in the shared constant, against decision T6-D1). M12 to M29 are the builder's
own: the re-entry flag and its error path, readiness, delete, the server, Rainstar and
fill type gates, the dirty mark, the no-footprint line, the step cap, the tank on
sprayVehicle, the context opened before the engine sets the fill type, a wrong corner,
and the guards that keep an SCS error out of the engine's tick (M28, M29). Not run, and
why: removing `ctx.vehicle ~= vehicle` from the end wrapper is equivalent in the
engine's flow (every tick raises the start event first, which closes and replaces the
context); removing `math.max(0, ...)` on the drop is equivalent (a drop at or below 0
writes nothing in _spread and in spreadLitres); removing only `h.live = false` from
delete is equivalent (delete also drops `_hooks`, and `_isReady` then refuses), so M17
removes both.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs_t6.py   (--list prints the ids; --only M1,M3 runs some)
"""
import hashlib
import io
import os
import re
import shutil
import subprocess
import sys

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
BAR = 'SCS-T6-sprayer_water_spec_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "SI": os.path.join(ROOT, *['src', 'SprayerIntegration.lua']),
    "SMS2": os.path.join(ROOT, *['src', 'SoilMoistureSpread.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', "class-only install: the wraps on Sprayer.processSprayerArea (development's hook point)", 'SI',
     [('    Sprayer.onStartWorkAreaProcessing = h.start\n    Sprayer.onEndWorkAreaProcessing = h.finish\n    FSDensityMapUtil.updateSprayArea = h.spray\n', '    local psa = Sprayer.processSprayerArea\n    Sprayer.processSprayerArea = function(vehicle, workArea, dt)\n        h.start(vehicle, dt)\n        local a, b = psa(vehicle, workArea, dt)\n        h.finish(vehicle, dt, true)\n        return a, b\n    end\n    FSDensityMapUtil.updateSprayArea = h.spray\n', 1)]),
    ('M2', 'the litres of the tick written for each work area', 'SI',
     [('            integ:_guard("spread", integ._spread, integ, vehicle, ctx.footprints, math.max(0, before - after))\n', '            for _, fp in ipairs(ctx.footprints) do integ:_guard("spread", integ._spread, integ, vehicle, { fp }, math.max(0, before - after)) end\n', 1)]),
    ('M3', 'litres = usage, not the tank drop', 'SI',
     [('            integ:_guard("spread", integ._spread, integ, vehicle, ctx.footprints, math.max(0, before - after))\n', '            integ:_guard("spread", integ._spread, integ, vehicle, ctx.footprints, p.usage or 0)\n', 1)]),
    ('M4', 'the area in pixels (4 per m2) taken as m2', 'SI',
     [('    local watered, written = soil:spreadLitres(footprints, litres, step, perLitre)\n', '    local watered, written = soil:spreadLitres(footprints, litres / 4, step, perLitre)\n', 1)]),
    ('M5', "a world-aligned sampling grid over the footprint's box", 'SMS2',
     [('        local ns = math.max(1, math.ceil(math.sqrt(ax * ax + az * az) / step))\n        local nt = math.max(1, math.ceil(math.sqrt(bx * bx + bz * bz) / step))\n        for i = 0, ns - 1 do\n            local s = (i + 0.5) / ns\n            for j = 0, nt - 1 do\n                local t = (j + 0.5) / nt\n                out[#out + 1] = fp.x0 + s * ax + t * bx\n                out[#out + 1] = fp.z0 + s * az + t * bz\n                count = count + 1\n            end\n        end\n', '        local det = ax * bz - az * bx\n        local minX = math.min(fp.x0, fp.x1, fp.x2, fp.x1 + bx)\n        local maxX = math.max(fp.x0, fp.x1, fp.x2, fp.x1 + bx)\n        local minZ = math.min(fp.z0, fp.z1, fp.z2, fp.z1 + bz)\n        local maxZ = math.max(fp.z0, fp.z1, fp.z2, fp.z1 + bz)\n        local x = math.floor(minX / step) * step + step * 0.5\n        while x < maxX do\n            local z = math.floor(minZ / step) * step + step * 0.5\n            while z < maxZ do\n                local px, pz = x - fp.x0, z - fp.z0\n                local s = (px * bz - pz * bx) / det\n                local t = (ax * pz - az * px) / det\n                if s >= 0 and s <= 1 and t >= 0 and t <= 1 then\n                    out[#out + 1] = x\n                    out[#out + 1] = z\n                    count = count + 1\n                end\n                z = z + step\n            end\n            x = x + step\n        end\n', 1)]),
    ('M6', 'the AI buy-mode usage injection kept', 'SI',
     [('        vehicle[busy] = nil\n        h.origStart(vehicle, ...)\n        integ:_guard("open", integ._openContext, integ, vehicle)\n', '        vehicle[busy] = nil\n        h.origStart(vehicle, ...)\n        local wp = vehicle.spec_sprayer ~= nil and vehicle.spec_sprayer.workAreaParameters or nil\n        local mi = g_currentMission ~= nil and g_currentMission.missionInfo or nil\n        if wp ~= nil and mi ~= nil and vehicle.getIsAIActive ~= nil and vehicle:getIsAIActive()\n                and mi.helperBuyFertilizer == true then\n            wp.usage = (vehicle.lastSpeedReal or 0) * (wp.width or 3.0) * 0.1\n        end\n        integ:_guard("open", integ._openContext, integ, vehicle)\n', 1)]),
    ('M7', 'a hooked-once flag on the Sprayer class', 'SI',
     [('    if self.isInitialized then return end\n    if Sprayer == nil', '    if self.isInitialized then return end\n    if Sprayer ~= nil and Sprayer.scsWaterHooked then self.isInitialized = true; return end\n    if Sprayer == nil', 1), ('    self._hooks = h\n', '    self._hooks = h\n    Sprayer.scsWaterHooked = true\n', 1)]),
    ('M8', 'the full litres to the cell under the start corner', 'SI',
     [('    local watered, written = soil:spreadLitres(footprints, litres, step, perLitre)\n', '    local watered, written = {}, 0\n    local farmland = g_farmlandManager:getFarmlandAtWorldPosition(fp1.x0, fp1.z0)\n    if farmland ~= nil then\n        local g = grain or 10\n        if soil:applyWaterAtCell(farmland.id, fp1.x0, fp1.z0, litres / (g * g) * perLitre) then\n            watered[farmland.id] = true\n            written = litres\n        end\n    end\n', 1)]),
    ('M9', 'no stale-context close at start', 'SI',
     [('        -- A tick that an error stopped never reached its end: close its context.\n        integ._ctx = nil\n', '', 1)]),
    ('M10', 'the x5 dropped (against decision T6-D1)', 'SI',
     [('SprayerIntegration.SPRAYER_WATER_FACTOR = 5.0\n', 'SprayerIntegration.SPRAYER_WATER_FACTOR = 1.0\n', 1)]),
    ('M11', 'the x5 put into the shared constant (also on the Rainstar)', 'SI',
     [('SprayerIntegration.MOISTURE_PER_LITER_PER_SQM = 0.0024\n', 'SprayerIntegration.MOISTURE_PER_LITER_PER_SQM = 0.0024 * 5\n', 1)]),
    ('M12', 'no re-entry flag check', 'SI',
     [('        if ctx == nil or ctx.vehicle ~= vehicle or vehicle[busy]\n                or integ:_guard("ready check", integ._isReady, integ) ~= true then\n', '        if ctx == nil or ctx.vehicle ~= vehicle\n                or integ:_guard("ready check", integ._isReady, integ) ~= true then\n', 1)]),
    ('M13', "the re-entry flag not cleared at the vehicle's next start (left set by an end-chain error)", 'SI',
     [('        integ._ctx = nil\n        vehicle[busy] = nil\n', '        integ._ctx = nil\n', 1)]),
    ('M14', 'the re-entry flag set only after the end chain (it never covers an inner layer)', 'SI',
     [('        vehicle[busy] = true\n        h.origEnd(vehicle, ...)\n        vehicle[busy] = nil\n', '        h.origEnd(vehicle, ...)\n', 1)]),
    ('M15', 'a layer whose manager is not ready writes', 'SI',
     [('    if type(m.isMissionWaterReady) == "function" and not m:isMissionWaterReady() then\n        return false\n    end\n', '', 1)]),
    ('M16', 'delete does not put back the engine functions', 'SI',
     [('        if Sprayer ~= nil then\n            if Sprayer.onStartWorkAreaProcessing == h.start then Sprayer.onStartWorkAreaProcessing = h.origStart end\n            if Sprayer.onEndWorkAreaProcessing == h.finish then Sprayer.onEndWorkAreaProcessing = h.origEnd end\n        end\n        if FSDensityMapUtil ~= nil and FSDensityMapUtil.updateSprayArea == h.spray then\n            FSDensityMapUtil.updateSprayArea = h.origSpray\n        end\n', '', 1)]),
    ('M17', 'delete leaves a wrapper that is not on top live (neither flag nor hooks dropped)', 'SI',
     [('        h.live = false\n', '', 1), ('    self._hooks = nil\n    self._ctx = nil\n    self.isInitialized = false\n', '    self._ctx = nil\n    self.isInitialized = false\n', 1)]),
    ('M18', 'the Rainstar not skipped', 'SI',
     [('    if IrrigatorSectorIntegration ~= nil and type(IrrigatorSectorIntegration.matchesType) == "function"\n            and IrrigatorSectorIntegration.matchesType(vehicle.typeName) then\n', '    if false and IrrigatorSectorIntegration ~= nil and type(IrrigatorSectorIntegration.matchesType) == "function"\n            and IrrigatorSectorIntegration.matchesType(vehicle.typeName) then\n', 1)]),
    ('M19', 'a client writes (no server check)', 'SI',
     [('    if not vehicle.isServer or not self:_isReady() then return end\n', '    if not self:_isReady() then return end\n', 1)]),
    ('M20', 'a dirty mark also when no field took water', 'SI',
     [('    local any = next(watered) ~= nil\n', '    local any = true\n', 1)]),
    ('M21', 'the no-footprint line on every tick', 'SI',
     [('        if not self._noFootprintLogged[vehicle] then\n', '        if true then\n', 1)]),
    ('M22', 'the step not capped at 1 m (half a cell only)', 'SI',
     [('    local step = math.min(SprayerIntegration.MAX_STEP_M, (grain or 10) * 0.5)\n', '    local step = (grain or 10) * 0.5\n', 1)]),
    ('M23', 'the tank read on the sprayer, not on sprayVehicle', 'SI',
     [('        local tank = p ~= nil and p.sprayVehicle or nil\n', '        local tank = vehicle\n', 1)]),
    ('M24', 'any fill type counted, not only WATER', 'SI',
     [('    if p == nil or water == nil or p.sprayFillType ~= water then return end\n', '    if p == nil then return end\n', 1)]),
    ('M25', 'the context opened before the engine sets the fill type', 'SI',
     [('        vehicle[busy] = nil\n        h.origStart(vehicle, ...)\n        integ:_guard("open", integ._openContext, integ, vehicle)\n', '        vehicle[busy] = nil\n        integ:_guard("open", integ._openContext, integ, vehicle)\n        h.origStart(vehicle, ...)\n', 1)]),
    ('M26', 'the far corner stored as the height corner', 'SI',
     [('            fps[#fps + 1] = { kind = "parallelogram", x0 = sx, z0 = sz, x1 = wx, z1 = wz, x2 = hx, z2 = hz }\n', '            fps[#fps + 1] = { kind = "parallelogram", x0 = sx, z0 = sz, x1 = wx, z1 = wz, x2 = wx + hx - sx, z2 = wz + hz - sz }\n', 1)]),
    ('M27', 'the context closed only at the start (not at the end)', 'SI',
     [('        local ctx = integ._ctx\n        integ._ctx = nil\n', '        local ctx = integ._ctx\n', 1)]),
    ('M28', 'no guard around the spread step', 'SI',
     [('            integ:_guard("spread", integ._spread, integ, vehicle, ctx.footprints, math.max(0, before - after))\n', '            integ:_spread(vehicle, ctx.footprints, math.max(0, before - after))\n', 1)]),
    ('M29', 'no guard around the context open', 'SI',
     [('        vehicle[busy] = nil\n        h.origStart(vehicle, ...)\n        integ:_guard("open", integ._openContext, integ, vehicle)\n', '        vehicle[busy] = nil\n        h.origStart(vehicle, ...)\n        integ:_openContext(vehicle)\n', 1)]),
]


def read(path):
    with io.open(path, "r", encoding="utf-8", newline="") as fh:
        return fh.read()


def write(path, s):
    with io.open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(s)


def digest(path):
    return hashlib.sha256(read(path).encode("utf-8")).hexdigest()[:12]


def run_bar():
    """(passed, failed, crashed, tail). A Lua error on the bar line is a crash."""
    proc = subprocess.run(["node", "run-tests.mjs"] + SELECT, cwd=HERE, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", (proc.stdout or "") + (proc.stderr or ""))
    m = BAR_RE.search(out)
    if not m:
        return None, None, False, out.strip()[-600:]
    crashed = "error" in m.group(1).lower()
    return int(m.group(2)), int(m.group(3)), crashed, m.group(0)


def apply(src, edits):
    for needle, repl, count in edits:
        n = src.count(needle)
        if n != count:
            crlf = needle.replace("\n", "\r\n")
            if src.count(crlf) != count:
                return None, "needle found %d time(s), expected %d: %r" % (n, count, needle[:60])
            needle, repl = crlf, repl.replace("\n", "\r\n")
        src = src.replace(needle, repl, count)
    return src, ""


def main(argv):
    if "--list" in argv:
        print(" ".join(m[0] for m in MUTATIONS))
        return 0
    only = None
    if "--only" in argv:
        only = set(argv[argv.index("--only") + 1].split(","))
        unknown = only - {m[0] for m in MUTATIONS}
        if unknown:
            print("ABORT: unknown mutant id(s): %s" % ", ".join(sorted(unknown)))
            return 1
    files = sorted(set(FILES.values()))
    stale = [f + ".bak" for f in files if os.path.exists(f + ".bak")]
    if stale:
        print("ABORT: a stale backup exists (an earlier run was killed mid-mutant): %s\n"
              "Restore the source from it (or from git) and delete it first." % ", ".join(stale))
        return 1
    base = {f: digest(f) for f in files}
    p, f, crashed, tail = run_bar()
    if p is None or crashed or f != 0 or p == 0:
        print("ABORT: the bar is not green before mutating.\n" + tail)
        return 1
    print("baseline        : %d passed, %d failed\n" % (p, f))

    killed, survived, unapplied = 0, [], []
    for mid, name, key, edits in MUTATIONS:
        if only is not None and mid not in only:
            continue
        label = "%s %s" % (mid, name)
        path = FILES[key]
        base_src = read(path)
        mutated, why = apply(base_src, edits)
        if mutated is None or mutated == base_src:
            unapplied.append(label)
            print("  %-48s MUTATION DID NOT APPLY (%s)" % (label, why or "no change"))
            continue
        shutil.copyfile(path, path + ".bak")
        try:
            write(path, mutated)
            mp, mf, mcrash, mtail = run_bar()
        finally:
            shutil.copyfile(path + ".bak", path)
            os.remove(path + ".bak")
        if mf is None:
            print("  %-48s DID NOT RUN\n%s" % (label, mtail))
            survived.append(label)
        elif mcrash:
            killed += 1
            print("  %-48s KILLED (the bar crashed: %s)" % (label, mtail))
        elif mf > 0:
            killed += 1
            print("  %-48s KILLED (%d red)" % (label, mf))
        else:
            survived.append(label)
            print("  %-48s SURVIVED" % label)

    if any(digest(f) != base[f] for f in files):
        print("\nRESULT: restore FAILED, a file is not byte-identical.")
        return 1
    p2, f2, c2, _ = run_bar()
    print("\nafter restore   : %d passed, %d failed (sources byte-identical)" % (p2, f2))
    if c2 or f2 != 0 or p2 != p:
        print("RESULT: the bar is not green again after restore.")
        return 1
    if unapplied or survived:
        print("RESULT: %d killed, %d SURVIVED, %d unapplied.%s%s" % (
            killed, len(survived), len(unapplied),
            (" Survived: " + "; ".join(survived) + ".") if survived else "",
            (" Not applied (a red result would be unattributable): " + "; ".join(unapplied) + ".") if unapplied else ""))
        return 1
    print("RESULT: %d killed, 0 survived, 0 unapplied." % killed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
