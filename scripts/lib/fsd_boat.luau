-- Coil FSD Boat Navigation module (scripts/lib/fsd_boat.luau)
-- Dedicated open-water routing for boats & jet skis (kind == 3).
-- Uses verified GTA VI 1.0.2.1 natives only:
--   * Cruise (> 80 m): 7-arg TASK::_TASK_VEHICLE_SAIL_TO_COORD (flags=9437191, p5=15.0, p6=4)
--   * Final docking (<= 80 m): 5-arg TASK::_TASK_VEHICLE_SAIL_TO_COORD (flags=15, <= 36 km/h, no anchor)
--   * WATER::GET_WATER_HEIGHT_NO_WAVES (water & open-water checks)

local M = {}

function M.init(B: any)
    local WATER_RADII = { 25.0, 60.0, 110.0, 180.0, 280.0, 420.0, 600.0 }
    local WATER_DIRS = 12
    local WATER_OPEN_OFFSET = 12.0
    local SAIL_CRUISE_FLAGS = 8388608 -- bit23 (0x800000)
    local SAIL_CRUISE_P5 = 15.0
    local SAIL_CRUISE_P6 = 4
    local DOCK_START_DIST = 80.0
    local DOCK_RESUME_DIST = 120.0
    local DOCK_STOP_DIST = 45.0
    local DOCK_MAX_SPEED = 10.0 -- ~36 km/h
    local DOCK_STOP_SPEED = 1.4 -- ~5 km/h
    local DOCK_STOP_HOLD_MS = 2000.0

    local rt = {
        log_at_ms = 0.0,
        dock_mode = false,
        stopped_since_ms = 0.0,
    }

    local function water_at_detail(x: number, y: number, fallback_z: number): (boolean, number, string)
        if B.is_missing("WATER::GET_WATER_HEIGHT_NO_WAVES") then
            return false, 0.0, "missing_native"
        end
        local ok_hz, gz = B.try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", x, y)
        local known = ok_hz and B.is_finite(gz) and gz > -200.0 and gz < 3000.0
        local probe_z = (if known then gz else fallback_z) + 40.0
        local wbuf = B.get_water_buf()
        buffer.writef32(wbuf, 0, -9999.0)
        buffer.writef32(wbuf, 4, -9999.0)
        buffer.writef32(wbuf, 8, -9999.0)
        local ok_w, has_w = B.try_call("WATER::GET_WATER_HEIGHT_NO_WAVES", "v3,buf->b", x, y, probe_z, wbuf)
        local gzs = if known then string.format("%.1f", gz) else "?"
        if not ok_w then
            return false, 0.0, string.format("err(g%s)", gzs)
        end
        if has_w ~= true then
            return false, 0.0, string.format("hwF(g%s,p%.0f)", gzs, probe_z)
        end
        local water_z = buffer.readf32(wbuf, 0)
        if not B.is_finite(water_z) or water_z < -200.0 or water_z > 2000.0 then
            return false, 0.0, string.format("bw=%.1f(g%s)", water_z, gzs)
        end
        return true, water_z, string.format("ok(w%.1f,g%s)", water_z, gzs)
    end

    local function water_at(x: number, y: number, fallback_z: number): (boolean, number)
        local ok, wz = water_at_detail(x, y, fallback_z)
        return ok, wz
    end

    local function open_water(x: number, y: number, fallback_z: number): (boolean, number)
        local ok0, wz = water_at(x, y, fallback_z)
        if not ok0 then
            return false, 0.0
        end
        local off = WATER_OPEN_OFFSET
        if not water_at(x + off, y, fallback_z)
            or not water_at(x - off, y, fallback_z)
            or not water_at(x, y + off, fallback_z)
            or not water_at(x, y - off, fallback_z)
        then
            return false, 0.0
        end
        return true, wz
    end

    local function water_near(x: number, y: number, fallback_z: number): (boolean, number, number, number)
        if B.is_missing("WATER::GET_WATER_HEIGHT_NO_WAVES") then
            return false, x, y, fallback_z
        end
        local ok0, z0 = open_water(x, y, fallback_z)
        if ok0 then
            return true, x, y, z0
        end
        local step = (math.pi * 2.0) / WATER_DIRS
        for _, radius in ipairs(WATER_RADII) do
            for i = 0, WATER_DIRS - 1 do
                local ang = i * step
                local cx = x + radius * math.cos(ang)
                local cy = y + radius * math.sin(ang)
                local ok_c, cz = open_water(cx, cy, fallback_z)
                if ok_c then
                    return true, cx, cy, cz
                end
            end
        end
        return false, x, y, fallback_z
    end

    local function issue_sail(me: string, veh: string, dest_x: number, dest_y: number, dest_z: number, pace: number, dest_src: string?): boolean
        B.try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        rt.dock_mode = false
        rt.stopped_since_ms = 0.0
        local ok_vm, est_max = B.try_call("VEHICLE::GET_VEHICLE_ESTIMATED_MAX_SPEED", "h->f32", veh)
        local vmax_kmh = if ok_vm and B.is_finite(est_max) then est_max * 3.6 else -1.0
        local ok_bm = B.try_call(
            "TASK::_TASK_VEHICLE_SAIL_TO_COORD",
            "h,h,v3,f32,i32,f32,i32->",
            me,
            veh,
            dest_x,
            dest_y,
            dest_z,
            pace,
            SAIL_CRUISE_FLAGS,
            SAIL_CRUISE_P5,
            SAIL_CRUISE_P6
        )
        vise.log(string.format(
            "fsd: boat_sail -> (%.1f, %.1f, %.1f) src=%s pace=%.1f(%.0fkm/h) vmax=%.1fkm/h p4=%d p5=%.1f p6=%d ok=%s",
            dest_x,
            dest_y,
            dest_z,
            dest_src or "reissue",
            pace,
            pace * 3.6,
            vmax_kmh,
            SAIL_CRUISE_FLAGS,
            SAIL_CRUISE_P5,
            SAIL_CRUISE_P6,
            tostring(ok_bm)
        ))
        return ok_bm
    end

    local function issue_dock_15(me: string, veh: string, dest_x: number, dest_y: number, dest_z: number, pace: number): boolean
        B.try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        local dock_pace = math.min(pace, DOCK_MAX_SPEED)
        local ok_dk = B.try_call(
            "TASK::_TASK_VEHICLE_SAIL_TO_COORD",
            "h,h,v3,f32,i32->",
            me,
            veh,
            dest_x,
            dest_y,
            dest_z,
            dock_pace,
            15
        )
        vise.log(string.format(
            "fsd: boat_dock_switch -> (%.1f, %.1f, %.1f) pace=%.1f sig=5arg flags=15 anchor=off ok=%s",
            dest_x, dest_y, dest_z, dock_pace, tostring(ok_dk)
        ))
        return ok_dk
    end

    local function reset()
        rt.log_at_ms = 0.0
        rt.dock_mode = false
        rt.stopped_since_ms = 0.0
    end

    -- Two-phase boat controller:
    --   * > 80 m: stays on 7-arg SAIL_TO_COORD (flags=9437191) with 1 Hz telemetry.
    --   * <= 80 m: hands off ONCE to 5-arg SAIL_TO_COORD (flags=15, <= 36 km/h, NO anchor) to dock/approach.
    -- Returns true when boat stopped gently near destination (<= 45 m, < 5 km/h for >= 2 s).
    local function avoid_tick(me: string, veh: string, px: number, py: number, pz: number, dest_x: number, dest_y: number, dest_z: number, pace: number, speed: number, left: number, now_ms: number): boolean
        if left <= DOCK_START_DIST and not rt.dock_mode then
            rt.dock_mode = true
            rt.stopped_since_ms = 0.0
            issue_dock_15(me, veh, dest_x, dest_y, dest_z, pace)
        elseif left > DOCK_RESUME_DIST and rt.dock_mode then
            issue_sail(me, veh, dest_x, dest_y, dest_z, pace, "boat_resume_cruise")
        end

        local arrived_near = false
        if rt.dock_mode and left <= DOCK_STOP_DIST and speed < DOCK_STOP_SPEED then
            if rt.stopped_since_ms <= 0.0 then
                rt.stopped_since_ms = now_ms
            elseif (now_ms - rt.stopped_since_ms) >= DOCK_STOP_HOLD_MS then
                arrived_near = true
            end
        else
            rt.stopped_since_ms = 0.0
        end

        if now_ms >= rt.log_at_ms or arrived_near then
            rt.log_at_ms = now_ms + 1000.0
            local ok_s, wz_s, s_why = water_at_detail(px, py, pz)
            local ok_h0, h0 = B.try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", 0)
            local c0 = -1
            if ok_h0 and h0 == true then
                local ok_c0, cnt0 = B.try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", 0)
                if ok_c0 and B.is_finite(cnt0) then c0 = cnt0 end
            end
            local ok_h1, h1 = B.try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", 1)
            local c1 = -1
            if ok_h1 and h1 == true then
                local ok_c1, cnt1 = B.try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", 1)
                if ok_c1 and B.is_finite(cnt1) then c1 = cnt1 end
            end
            local stop_ms = if rt.stopped_since_ms > 0.0 then (now_ms - rt.stopped_since_ms) else 0.0
            vise.log(string.format(
                "fsd: boat_diag ph=%s L=%.0fm %.0fkm/h (%.0f,%.0f,%.1f)->(%.0f,%.0f) w=%s(%s,%.1f) gps0=%s(%d) gps1=%s(%d) stp=%.0fms",
                if rt.dock_mode then "dock15" else "cruise",
                left, speed * 3.6, px, py, pz, dest_x, dest_y,
                if ok_s then "T" else "F", s_why, wz_s,
                if ok_h0 and h0 == true then "T" else "F", c0,
                if ok_h1 and h1 == true then "T" else "F", c1,
                stop_ms
            ))
        end
        return arrived_near
    end

    return {
        water_at = water_at,
        open_water = open_water,
        water_near = water_near,
        issue_sail = issue_sail,
        avoid_tick = avoid_tick,
        reset = reset,
    }
end

return M
