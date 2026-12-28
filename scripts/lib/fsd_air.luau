-- Coil FSD Air Navigation module (scripts/lib/fsd_air.luau)
-- Dedicated helicopter & plane routing using verified GTA VI 1.0.2.1 natives:
--   * Heli cruise (> 220 m), smooth deceleration approach (60..220 m), and real landing (mode 19, flag 8224).
--     Water destinations or steep slopes gently hover-handoff at ~15 m AGL instead of sinking/crashing.
--   * Plane smooth stepped straight climb (1500 m ahead of nose, +60 m Z steps, turbulence 0, gear retract).
--   * Plane arrival (#3 runway alignment) intentionally untouched: hands controls back at <= 250 m.

local M = {}

function M.init(B: any)
    local ZERO_HANDLE = B.ZERO_HANDLE
    local MISSION_GOTO = 4
    local MISSION_LAND = 17 -- 1.0.2.1 LAND at coord (18=LAND_AND_WAIT, 19=CRASH, 20=PULL_OVER)
    local LAND_FLAGS = 0 -- mode 17 LAND at coord (flag 0 verified smooth touchdown in 1.0.2.1!)
    local LAND_PACE = 6.0
    local LAND_RADIUS = 5.0
    local LAND_TIMEOUT_MS = 45000.0
    local HOVER_TIMEOUT_MS = 25000.0
    local TOUCHDOWN_HOLD_MS = 500.0
    local TOUCHDOWN_AGL_M = 3.5
    local HELI_MIN_NORMAL_Z = 0.90
    local HELI_MAX_SPREAD_M = 1.2
    local HELI_INNER_OFFSET_M = 6.0
    local HELI_ROTOR_OFFSET_M = 9.0
    local HELI_SEARCH_RINGS = {
        { 14.0, 16 }, { 28.0, 16 }, { 44.0, 16 },
        { 62.0, 24 }, { 82.0, 24 }, { 105.0, 24 },
        { 130.0, 24 }, { 160.0, 24 }, { 195.0, 24 },
        { 230.0, 24 }, { 265.0, 24 }, { 300.0, 24 },
    }
    local HELI_SEARCH_PER_TICK = 6

    local rt = {
        heli_appr_tier = 0,
        heli_land_phase = "", -- "", "land19", "water_hover", "steep_hover"
        heli_land_started_ms = 0.0,
        heli_touch_since_ms = 0.0,
        heli_target_z = 0.0,
        heli_blocked_ev = false,
        heli_log_at_ms = 0.0,
        heli_search_x = 0.0,
        heli_search_y = 0.0,
        heli_search_z = 0.0,
        heli_search_cands = nil :: any,
        heli_search_idx = 0,
        heli_search_rej = { w = 0, g = 0, slp = 0, spr = 0, rd = 0, occ = 0, los = 0, box = 0, cap = 0, ray = 0 },
        heli_road_broken = false,
        heli_occ_broken = false,
        heli_ctr_why = "",
        heli_box_handle = 0,
        heli_box_cand = nil :: any,
        heli_box_stage = "", -- "box", "cap", "ray"
        heli_box_recheck = false,
        heli_box_rechecks = 0,
        heli_coll_cand = nil :: any,
        heli_coll_recheck = false,
        heli_coll_wait_until_ms = 0.0,
        heli_box_started_ms = 0.0,
        heli_box_broken = false,
        heli_box_logged_err = false,
        heli_cap_broken = false,
        heli_cap_logged_err = false,
        heli_ray_broken = false,
        heli_ray_logged_err = false,
        heli_box_hit_buf = buffer.create(4),
        heli_box_end_buf = buffer.create(16),
        heli_box_nrm_buf = buffer.create(16),
        heli_box_ent_buf = buffer.create(16),
        heli_pad_x = 0.0,
        heli_pad_y = 0.0,
        heli_pad_z = 0.0,
        heli_pad_nz = 0.0,
        heli_pad_spr = 0.0,
        heli_pad_off = 0.0,
        heli_pad_src = "",
        heli_pad_brake_tier = 0,
        plane_phase = "", -- "", "climb", "cruise", "descent"
        plane_step_z = 0.0,
        plane_cruise_z = 0.0,
        plane_end_z = 0.0,
        plane_end_z_src = "",
        plane_tod_m = 0.0,
        plane_step_at_ms = 0.0,
        plane_gear_retracted = false,
        plane_log_at_ms = 0.0,
        plane_turb_ok = false,
    }

    local function read_telemetry(veh: string, px: number, py: number, pz: number)
        local agl = B.height_agl(veh, pz, px, py)
        local ok_s, spd = B.try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
        local cur_spd = if ok_s and B.is_finite(spd) then spd else 0.0
        local ok_v, _vx, _vy, vz = B.try_call("ENTITY::GET_ENTITY_VELOCITY", "h->v3", veh)
        local cur_vz = if ok_v and B.is_finite(vz) then vz else 0.0
        local ok_r, pitch, roll, yaw = B.try_call("ENTITY::GET_ENTITY_ROTATION", "h,i32->v3", veh, 2)
        local p = if ok_r and B.is_finite(pitch) then pitch else 0.0
        local r = if ok_r and B.is_finite(roll) then roll else 0.0
        local h = if ok_r and B.is_finite(yaw) then yaw else 0.0
        local ok_a, in_air = B.try_call("ENTITY::IS_ENTITY_IN_AIR", "h->b", veh)
        local ok_w, on_wh = B.try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
        local ok_mt, mt = B.try_call("TASK::GET_ACTIVE_VEHICLE_MISSION_TYPE", "h->i32", veh)
        local act_m = if ok_mt and B.is_finite(mt) then mt else -1
        local ok_er, eng_on = B.try_call("VEHICLE::GET_IS_VEHICLE_ENGINE_RUNNING", "h->b", veh)
        local ok_eh, eng_hp = B.try_call("VEHICLE::GET_VEHICLE_ENGINE_HEALTH", "h->f32", veh)
        return agl, cur_spd, cur_vz, p, r, h, (ok_a and in_air == true), (ok_w and on_wh == true), act_m,
            (if ok_er then tostring(eng_on) else "err"), (if ok_eh and B.is_finite(eng_hp) then eng_hp else -1.0)
    end

    local function release_ped_block(me: string)
        if rt.heli_blocked_ev then
            rt.heli_blocked_ev = false
            B.try_call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", me, false)
        end
    end

    local function reset(me: string?)
        if me ~= nil then
            release_ped_block(me)
        elseif rt.heli_blocked_ev then
            local ok_me, ped = B.try_call("PLAYER::PLAYER_PED_ID", "->h")
            if ok_me and ped ~= nil then release_ped_block(ped) end
        end
        rt.heli_appr_tier = 0
        rt.heli_land_phase = ""
        rt.heli_land_started_ms = 0.0
        rt.heli_touch_since_ms = 0.0
        rt.heli_target_z = 0.0
        rt.heli_log_at_ms = 0.0
        rt.heli_search_cands = nil
        rt.heli_search_idx = 0
        rt.heli_box_handle = 0
        rt.heli_box_cand = nil
        rt.heli_box_stage = ""
        rt.heli_box_recheck = false
        rt.heli_box_rechecks = 0
        rt.heli_coll_cand = nil
        rt.heli_coll_recheck = false
        rt.heli_coll_wait_until_ms = 0.0
        rt.heli_pad_brake_tier = 0
        rt.plane_phase = ""
        rt.plane_step_z = 0.0
        rt.plane_cruise_z = 0.0
        rt.plane_end_z = 0.0
        rt.plane_end_z_src = ""
        rt.plane_tod_m = 0.0
        rt.plane_step_at_ms = 0.0
        rt.plane_gear_retracted = false
        rt.plane_log_at_ms = 0.0
        rt.plane_turb_ok = false
    end

    local function call_heli_mission(me: string, veh: string, tx: number, ty: number, tz: number, mode: number, pace: number, radius: number, hdg: number, p9: number, p10: number, p11: number): boolean
        return B.try_call(
            "TASK::TASK_HELI_MISSION",
            "h,h,h,h,v3,i32,f32,f32,f32,i32,f32,i32,v3,v3->",
            me, veh, ZERO_HANDLE, ZERO_HANDLE,
            tx, ty, tz,
            mode, pace, radius, hdg, p9, p10, p11,
            0.0, 0.0, 0.0,
            0.0, 0.0, 0.0
        )
    end

    local function issue_heli_cruise(me: string, veh: string, dest_x: number, dest_y: number, dest_z: number, pace: number, halt: number, dest_src: string?): boolean
        B.try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        release_ped_block(me)
        rt.heli_appr_tier = 0
        rt.heli_land_phase = ""
        rt.heli_touch_since_ms = 0.0
        local ok_hm = call_heli_mission(me, veh, dest_x, dest_y, dest_z + halt, MISSION_GOTO, pace, 20.0, -1.0, math.floor(halt), halt, 0)
        local ok_mt, mt = B.try_call("TASK::GET_ACTIVE_VEHICLE_MISSION_TYPE", "h->i32", veh)
        vise.log(string.format(
            "fsd: heli_cruise -> (%.1f, %.1f, %.1f) src=%s pace=%.1f alt=+%.0fm ok=%s act_m=%s",
            dest_x, dest_y, dest_z + halt, dest_src or "reissue", pace, halt, tostring(ok_hm),
            if ok_mt then tostring(mt) else "err"
        ))
        return ok_hm
    end

    -- Smooth deceleration approach (60..220 m) + 1 Hz telemetry so the heli slows down before landing instead of orbiting.
    local function heli_tick(me: string, veh: string, px: number, py: number, pz: number, dest_x: number, dest_y: number, dest_z: number, pace: number, halt: number, left: number, now_ms: number)
        local want_tier = 0
        local appr_pace = pace
        local appr_alt = halt
        if left <= 140.0 then
            want_tier = 2
            appr_pace = math.min(pace, 10.0) -- ~36 km/h
            appr_alt = math.min(halt, 35.0)
        elseif left <= 220.0 then
            want_tier = 1
            appr_pace = math.min(pace, 22.0) -- ~79 km/h
            appr_alt = math.min(halt, 55.0)
        end
        if want_tier > rt.heli_appr_tier then
            rt.heli_appr_tier = want_tier
            local ok_ap = call_heli_mission(me, veh, dest_x, dest_y, dest_z + appr_alt, MISSION_GOTO, appr_pace, 15.0, -1.0, math.floor(appr_alt), appr_alt, 0)
            vise.log(string.format("fsd: heli_approach tier=%d L=%.0fm pace=%.1f alt=+%.0fm ok=%s", want_tier, left, appr_pace, appr_alt, tostring(ok_ap)))
        elseif want_tier == 0 and rt.heli_appr_tier > 0 then
            rt.heli_appr_tier = 0
        end

        if now_ms >= rt.heli_log_at_ms then
            rt.heli_log_at_ms = now_ms + 1000.0
            local agl, spd, vz, p, r, _h, in_air, on_wh, act_m = read_telemetry(veh, px, py, pz)
            vise.log(string.format(
                "fsd: heli_diag ph=c%d L=%.0fm agl=%.1fm %.0fkm/h vz=%.1f p=%.0f r=%.0f air=%s whl=%s am=%d",
                rt.heli_appr_tier, left, agl, spd * 3.6, vz, p, r,
                if in_air then "T" else "F", if on_wh then "T" else "F", act_m
            ))
        end
    end

    -- Validates a dry, flat, obstacle-free 20 m diameter rotor footprint around (cx, cy):
    -- 4 inner cardinal points (±6 m) + 8 outer ring points every 45 deg (±10 m), spread <= 1.2 m.
    -- Returns (ok, ground_z, min_nz, dz_spread, reason).
    local function check_landing_spot(veh: string, cx: number, cy: number, ref_z: number): (boolean, number, number, number, string)
        local is_w = B.water_at(cx, cy, ref_z)
        if is_w then return false, ref_z, 0.0, 0.0, "w" end
        local probe_z = ref_z + 60.0
        local ok0, gz0, nz0 = B.probe_ground_z(cx, cy, probe_z)
        if not ok0 then return false, ref_z, 0.0, 0.0, "g" end
        if nz0 < HELI_MIN_NORMAL_Z then return false, gz0, nz0, 0.0, "slp" end

        local min_gz, max_gz, min_nz = gz0, gz0, nz0
        local ri = HELI_INNER_OFFSET_M
        local ro = HELI_ROTOR_OFFSET_M
        local rd = ro * 0.70710678
        local offsets = {
            { ri, 0.0 }, { -ri, 0.0 }, { 0.0, ri }, { 0.0, -ri },
            { ro, 0.0 }, { -ro, 0.0 }, { 0.0, ro }, { 0.0, -ro },
            { rd, rd }, { -rd, rd }, { rd, -rd }, { -rd, -rd },
        }
        for _, o in ipairs(offsets) do
            local sx, sy = cx + o[1], cy + o[2]
            if B.water_at(sx, sy, gz0) then
                return false, gz0, min_nz, max_gz - min_gz, "w"
            end
            local ok_s, gzs, nzs = B.probe_ground_z(sx, sy, gz0 + 25.0)
            if not ok_s then return false, gz0, min_nz, max_gz - min_gz, "g" end
            if nzs < min_nz then min_nz = nzs end
            if nzs < HELI_MIN_NORMAL_Z then return false, gz0, min_nz, max_gz - min_gz, "slp" end
            if gzs < min_gz then min_gz = gzs end
            if gzs > max_gz then max_gz = gzs end
        end
        local spread = max_gz - min_gz
        if spread > HELI_MAX_SPREAD_M then
            return false, gz0, min_nz, spread, "spr"
        end

        -- Avoid active streets, narrow medians, and adjacent sidewalks with palms/streetlamps (center + ±6 m + ±12 m ring).
        if not rt.heli_road_broken then
            local rd_pts = {
                { 0.0, 0.0 },
                { 6.0, 0.0 }, { -6.0, 0.0 }, { 0.0, 6.0 }, { 0.0, -6.0 },
                { 12.0, 0.0 }, { -12.0, 0.0 }, { 0.0, 12.0 }, { 0.0, -12.0 },
                { 8.5, 8.5 }, { -8.5, 8.5 }, { 8.5, -8.5 }, { -8.5, -8.5 },
            }
            for _, p in ipairs(rd_pts) do
                local ok_rd, on_rd = B.try_call("PATH::IS_POINT_ON_ROAD", "v3,h->b", cx + p[1], cy + p[2], gz0, ZERO_HANDLE)
                if not ok_rd then
                    rt.heli_road_broken = true
                    vise.log(string.format("fsd: heli_road_err ok=false val=%s -> skip road filter", tostring(on_rd)))
                    break
                elseif on_rd == true then
                    return false, gz0, min_nz, spread, "rd"
                end
            end
        end

        -- Avoid parked vehicles and pedestrians inside the 9 m rotor radius.
        if not rt.heli_occ_broken then
            local ok_oc, is_occ = B.try_call(
                "MISC::IS_POSITION_OCCUPIED",
                "v3,f32,b,b,b,b,b,h,b->b",
                cx, cy, gz0 + 1.5, 9.0, false, true, true, false, false, veh, false
            )
            if not ok_oc then
                rt.heli_occ_broken = true
                vise.log(string.format("fsd: heli_occ_err ok=false val=%s -> skip occ filter", tostring(is_occ)))
            elseif is_occ == true then
                return false, gz0, min_nz, spread, "occ"
            end
        end

        -- Check overhead/column clearance (trees, canopies, poles, walls, buildings) from the heli.
        local ok_l1, clr1 = B.try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, cx, cy, gz0 + 3.5, 17)
        if ok_l1 and clr1 == false then return false, gz0, min_nz, spread, "los" end
        local ok_l2, clr2 = B.try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, cx, cy, gz0 + 10.0, 17)
        if ok_l2 and clr2 == false then return false, gz0, min_nz, spread, "los" end
        return true, gz0, min_nz, spread, "ok"
    end

    local function engage_land17(me: string, veh: string, lx: number, ly: number, land_z: number, nz: number, spr: number, off_m: number, src: string, now_ms: number): boolean
        rt.heli_land_phase = "land17"
        rt.heli_target_z = land_z
        rt.heli_pad_x, rt.heli_pad_y, rt.heli_pad_z = lx, ly, land_z
        rt.heli_land_started_ms = now_ms
        rt.heli_touch_since_ms = 0.0
        rt.heli_log_at_ms = 0.0
        rt.heli_search_cands = nil
        B.try_call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", me, true)
        rt.heli_blocked_ev = true
        -- Keep blades/engine alive, do NOT call CLEAR_PED_TASKS before land17!
        local ok_er0, eng0 = B.try_call("VEHICLE::GET_IS_VEHICLE_ENGINE_RUNNING", "h->b", veh)
        local ok_eh0, hp0 = B.try_call("VEHICLE::GET_VEHICLE_ENGINE_HEALTH", "h->f32", veh)
        local ok_ld = call_heli_mission(me, veh, lx, ly, land_z, MISSION_LAND, LAND_PACE, LAND_RADIUS, -1.0, 0, 0.0, LAND_FLAGS)
        local ok_mt, mt = B.try_call("TASK::GET_ACTIVE_VEHICLE_MISSION_TYPE", "h->i32", veh)
        vise.log(string.format(
            "fsd: heli_land start=land17 src=%s off=%.0fm (%.1f,%.1f,%.1f) nz=%.2f spr=%.2fm m=%d p=%.1f r=%.1f f=%d eng=%s/%.0f ok=%s am=%s",
            src, off_m, lx, ly, land_z, nz, spr, MISSION_LAND, LAND_PACE, LAND_RADIUS, LAND_FLAGS,
            if ok_er0 then tostring(eng0) else "err",
            if ok_eh0 and B.is_finite(hp0) then hp0 else -1.0,
            tostring(ok_ld),
            if ok_mt then tostring(mt) else "err"
        ))
        return ok_ld
    end

    -- Starts landing sequence at <= 60 m:
    --   * Marked point is water -> hover gently at ~15 m AGL.
    --   * Marked point is dry, flat, and clear -> land17 immediately.
    --   * Marked point is blocked (trees/poles/slope/spread) -> search up to 100 m across ticks.
    -- Starts an async 3-stage overhead probe from above on a candidate:
    --   "box": 18x18x18 m box (gz+1.5..gz+19.5 m)
    --   "cap": vertical capsule r=9 m (gz+10.5..gz+20.0 m; bottom clears gz+1.5 m)
    --   "ray": vertical center LOS probe (gz+25.0..gz+1.2 m)
    -- All use flags=-1, options=0 so foliage/semi-transparent palms aren't skipped.
    local function start_probe_stage(veh: string, stage: string, cx: number, cy: number, gz: number, now_ms: number): boolean
        local ok_p, handle = false, 0
        if stage == "box" then
            if rt.heli_box_broken then return false end
            ok_p, handle = B.try_call(
                "SHAPETEST::START_SHAPE_TEST_BOX",
                "v3,v3,v3,i32,i32,h,i32->i32",
                cx, cy, gz + 10.5,
                18.0, 18.0, 18.0,
                0.0, 0.0, 0.0,
                2, -1, veh, 0
            )
            if not ok_p or not B.is_finite(handle) or handle == 0 then
                if not rt.heli_box_logged_err then
                    rt.heli_box_logged_err = true
                    vise.log(string.format("fsd: heli_probe_err stage=box ok=%s h=%s -> skip box", tostring(ok_p), tostring(handle)))
                end
                rt.heli_box_broken = true
                return false
            end
        elseif stage == "cap" then
            if rt.heli_cap_broken then return false end
            ok_p, handle = B.try_call(
                "SHAPETEST::START_SHAPE_TEST_CAPSULE",
                "v3,v3,f32,i32,h,i32->i32",
                cx, cy, gz + 20.0,
                cx, cy, gz + 10.5,
                9.0, -1, veh, 0
            )
            if not ok_p or not B.is_finite(handle) or handle == 0 then
                if not rt.heli_cap_logged_err then
                    rt.heli_cap_logged_err = true
                    vise.log(string.format("fsd: heli_probe_err stage=cap ok=%s h=%s -> skip cap", tostring(ok_p), tostring(handle)))
                end
                rt.heli_cap_broken = true
                return false
            end
        elseif stage == "ray" then
            if rt.heli_ray_broken then return false end
            ok_p, handle = B.try_call(
                "SHAPETEST::START_SHAPE_TEST_LOS_PROBE",
                "v3,v3,i32,h,i32->i32",
                cx, cy, gz + 25.0,
                cx, cy, gz + 1.2,
                -1, veh, 0
            )
            if not ok_p or not B.is_finite(handle) or handle == 0 then
                if not rt.heli_ray_logged_err then
                    rt.heli_ray_logged_err = true
                    vise.log(string.format("fsd: heli_probe_err stage=ray ok=%s h=%s -> skip ray", tostring(ok_p), tostring(handle)))
                end
                rt.heli_ray_broken = true
                return false
            end
        else
            return false
        end
        rt.heli_box_handle = handle
        rt.heli_box_stage = stage
        rt.heli_box_started_ms = now_ms
        return true
    end

    local function next_probe_stage(stage: string): string?
        if stage == "" then return "box" end
        if stage == "box" then return "cap" end
        if stage == "cap" then return "ray" end
        return nil
    end

    local function start_box_check(veh: string, cx: number, cy: number, gz: number, nz: number, spr: number, off_m: number, src: string, now_ms: number, is_recheck: boolean?): boolean
        if rt.heli_box_broken and rt.heli_cap_broken and rt.heli_ray_broken then
            return false
        end
        B.try_call("STREAMING::REQUEST_COLLISION_AT_COORD", "v3->", cx, cy, gz)
        -- Defer shapetest by 200 ms so collision bounds at the candidate finish streaming in.
        rt.heli_coll_cand = { cx, cy, gz, nz, spr, off_m, src }
        rt.heli_coll_recheck = is_recheck == true
        rt.heli_coll_wait_until_ms = now_ms + 200.0
        return true
    end

    -- Polls active box check. Returns "pending", "clear", "hit", or "err".
    local function poll_box_check(now_ms: number): (string, string)
        if rt.heli_box_handle == 0 then return "err", "no_handle" end
        buffer.writeu32(rt.heli_box_hit_buf, 0, 0)
        buffer.writef32(rt.heli_box_end_buf, 0, 0.0)
        buffer.writef32(rt.heli_box_end_buf, 4, 0.0)
        buffer.writef32(rt.heli_box_end_buf, 8, 0.0)
        buffer.writef32(rt.heli_box_nrm_buf, 0, 0.0)
        buffer.writef32(rt.heli_box_nrm_buf, 4, 0.0)
        buffer.writef32(rt.heli_box_nrm_buf, 8, 0.0)
        buffer.writeu32(rt.heli_box_ent_buf, 0, 0)
        local ok_r, res = B.try_call(
            "SHAPETEST::GET_SHAPE_TEST_RESULT",
            "i32,buf,buf,buf,buf,b->i32",
            rt.heli_box_handle,
            rt.heli_box_hit_buf,
            rt.heli_box_end_buf,
            rt.heli_box_nrm_buf,
            rt.heli_box_ent_buf,
            true
        )
        if not ok_r or not B.is_finite(res) then
            if not rt.heli_box_logged_err then
                rt.heli_box_logged_err = true
                vise.log(string.format("fsd: heli_box_err poll ok=%s res=%s -> fallback ground-only", tostring(ok_r), tostring(res)))
            end
            rt.heli_box_broken = true
            rt.heli_box_handle = 0
            return "err", "call_fail"
        end
        if res == 1 then
            if (now_ms - rt.heli_box_started_ms) >= 900.0 then
                rt.heli_box_handle = 0
                return "err", "timeout"
            end
            return "pending", ""
        end
        local handle_done = rt.heli_box_handle
        rt.heli_box_handle = 0
        if res == 2 then
            local hit = buffer.readu32(rt.heli_box_hit_buf, 0) ~= 0
            if hit then
                local hx = buffer.readf32(rt.heli_box_end_buf, 0)
                local hy = buffer.readf32(rt.heli_box_end_buf, 4)
                local hz = buffer.readf32(rt.heli_box_end_buf, 8)
                local nx = buffer.readf32(rt.heli_box_nrm_buf, 0)
                local ny = buffer.readf32(rt.heli_box_nrm_buf, 4)
                local nz = buffer.readf32(rt.heli_box_nrm_buf, 8)
                local he = buffer.readu32(rt.heli_box_ent_buf, 0)
                return "hit", string.format("h=%d p5=T ent=%d (%.1f,%.1f,%.1f) n=(%.2f,%.2f,%.2f)", handle_done, he, hx, hy, hz, nx, ny, nz)
            end
            return "clear", string.format("h=%d p5=T", handle_done)
        end
        return "err", string.format("res=%d", res)
    end

    local function start_heli_land(me: string, veh: string, lx: number, ly: number, lz: number, now_ms: number): (boolean, string)
        B.try_call("STREAMING::REQUEST_COLLISION_AT_COORD", "v3->", lx, ly, lz)
        local is_w, wz = B.water_at(lx, ly, lz)
        rt.heli_land_started_ms = now_ms
        rt.heli_touch_since_ms = 0.0
        rt.heli_log_at_ms = 0.0
        rt.heli_box_handle = 0
        rt.heli_box_cand = nil
        rt.heli_box_stage = ""
        rt.heli_box_recheck = false
        rt.heli_box_rechecks = 0
        rt.heli_coll_cand = nil
        rt.heli_coll_recheck = false
        rt.heli_coll_wait_until_ms = 0.0

        if is_w then
            rt.heli_land_phase = "water_hover"
            rt.heli_target_z = wz
            local ok_wh = call_heli_mission(me, veh, lx, ly, wz + 15.0, MISSION_GOTO, 8.0, 12.0, -1.0, 15, 15.0, 0)
            vise.log(string.format("fsd: heli_land start=water_hover (%.1f,%.1f,wz=%.1f) ok=%s", lx, ly, wz, tostring(ok_wh)))
            return ok_wh, "water_hover"
        end

        -- Build 14..300 m dense ring search (16 dirs close, 24 dirs far; stops at closest verified clear spot).
        local cands = {}
        for _, ring in ipairs(HELI_SEARCH_RINGS) do
            local rad, dirs = ring[1], ring[2]
            local step = (math.pi * 2.0) / dirs
            for i = 0, dirs - 1 do
                local ang = i * step
                table.insert(cands, { lx + rad * math.cos(ang), ly + rad * math.sin(ang), rad })
            end
        end
        rt.heli_search_x = lx
        rt.heli_search_y = ly
        rt.heli_search_z = lz
        rt.heli_search_cands = cands
        rt.heli_search_idx = 1
        rt.heli_search_rej = { w = 0, g = 0, slp = 0, spr = 0, rd = 0, occ = 0, los = 0, box = 0, cap = 0, ray = 0 }

        local ok_s, gz, nz, spr, why = check_landing_spot(veh, lx, ly, lz)
        if ok_s then
            rt.heli_search_z = gz
            if start_box_check(veh, lx, ly, gz, nz, spr, 0.0, "center", now_ms) then
                rt.heli_land_phase = "search100"
                rt.heli_ctr_why = "box_pending"
                call_heli_mission(me, veh, lx, ly, gz + 25.0, MISSION_GOTO, 6.0, 12.0, -1.0, 25, 25.0, 0)
                vise.log(string.format("fsd: heli_land start=search100 ctr=box_check (%.1f,%.1f,%.1f) nz=%.2f spr=%.2fm", lx, ly, gz, nz, spr))
                return true, "search100"
            end
            local ok_ld = engage_land17(me, veh, lx, ly, gz, nz, spr, 0.0, "center", now_ms)
            return ok_ld, "land17"
        end

        rt.heli_land_phase = "search100"
        rt.heli_search_z = gz
        rt.heli_search_rej[why] = 1
        rt.heli_ctr_why = why
        call_heli_mission(me, veh, lx, ly, gz + 25.0, MISSION_GOTO, 6.0, 12.0, -1.0, 25, 25.0, 0)
        vise.log(string.format(
            "fsd: heli_land start=search100 ctr_why=%s (%.1f,%.1f,%.1f) nz=%.2f spr=%.2fm cands=%d",
            why, lx, ly, gz, nz, spr, #cands
        ))
        return true, "search100"
    end

    -- Monitors search100 (including async volume box probe), touchdown, or hover handoff.
    local function heli_land_tick(me: string, veh: string, now_ms: number): string?
        local ok_pp, ppx, ppy, ppz = B.try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        if not ok_pp or not B.is_finite(ppz) then return nil end
        local agl, spd, vz, p, r, _h, in_air, on_wh, act_m, eng_s, eng_hp = read_telemetry(veh, ppx, ppy, ppz)
        local elapsed = now_ms - rt.heli_land_started_ms
        local ph = rt.heli_land_phase
        local done_reason: string? = nil

        if ph == "search100" then
            if rt.heli_coll_cand ~= nil then
                if now_ms < rt.heli_coll_wait_until_ms then
                    return nil
                end
                local cc = rt.heli_coll_cand
                local rc = rt.heli_coll_recheck
                rt.heli_coll_cand = nil
                rt.heli_coll_recheck = false
                local st_first: string? = ""
                local launched = false
                while true do
                    st_first = next_probe_stage(st_first :: string)
                    if st_first == nil then break end
                    if start_probe_stage(veh, st_first, cc[1], cc[2], cc[3], now_ms) then
                        rt.heli_box_cand = cc
                        rt.heli_box_recheck = rc
                        launched = true
                        break
                    end
                end
                if launched then
                    return nil
                end
            end
            if rt.heli_box_handle ~= 0 then
                local st, info = poll_box_check(now_ms)
                if st == "pending" then
                    return nil
                end
                local bc = rt.heli_box_cand
                local stage_done = rt.heli_box_stage
                local is_recheck = rt.heli_box_recheck
                local d_heli = 0.0
                if bc ~= nil then
                    local dx, dy, dz = ppx - bc[1], ppy - bc[2], ppz - bc[3]
                    d_heli = math.sqrt(dx * dx + dy * dy + dz * dz)
                end
                if st == "hit" and bc ~= nil then
                    rt.heli_box_cand = nil
                    rt.heli_box_stage = ""
                    rt.heli_box_recheck = false
                    rt.heli_search_rej[stage_done] = (rt.heli_search_rej[stage_done] or 0) + 1
                    if bc[7] == "center" then rt.heli_ctr_why = stage_done end
                    vise.log(string.format("fsd: heli_probe_hit stage=%s re=%s off=%.0fm d_heli=%.0fm src=%s %s", stage_done, if is_recheck then "T" else "F", bc[6], d_heli, bc[7], info))
                elseif (st == "clear" or st == "err") and bc ~= nil then
                    -- Advance to next overhead stage (box -> cap -> ray) before accepting spot.
                    local nxt = next_probe_stage(stage_done)
                    while nxt ~= nil do
                        if start_probe_stage(veh, nxt, bc[1], bc[2], bc[3], now_ms) then
                            return nil
                        end
                        nxt = next_probe_stage(nxt)
                    end
                    rt.heli_box_cand = nil
                    rt.heli_box_stage = ""
                    rt.heli_box_recheck = false
                    local rej = rt.heli_search_rej
                    vise.log(string.format(
                        "fsd: heli_probe_clear re=%s off=%.0fm d_heli=%.0fm src=%s last=%s(%s) rej(w=%d g=%d slp=%d spr=%d rd=%d occ=%d los=%d box=%d cap=%d ray=%d)",
                        if is_recheck then "T" else "F", bc[6], d_heli, bc[7], stage_done, info,
                        rej.w, rej.g, rej.slp, rej.spr, rej.rd, rej.occ, rej.los, rej.box, rej.cap, rej.ray
                    ))
                    if not is_recheck and bc[6] > 10.0 then
                        -- Align at a capped 35 m above the clear spot and brake to a hover before descending straight down.
                        rt.heli_pad_x, rt.heli_pad_y, rt.heli_pad_z = bc[1], bc[2], bc[3]
                        rt.heli_pad_nz, rt.heli_pad_spr, rt.heli_pad_off, rt.heli_pad_src = bc[4], bc[5], bc[6], bc[7]
                        rt.heli_pad_brake_tier = 0
                        rt.heli_land_phase = "align_pad"
                        rt.heli_land_started_ms = now_ms
                        rt.heli_log_at_ms = 0.0
                        local align_z = bc[3] + 35.0
                        local align_pace = if bc[6] > 80.0 then 14.0 else 8.0
                        call_heli_mission(me, veh, bc[1], bc[2], align_z, MISSION_GOTO, align_pace, 4.0, -1.0, 35, 35.0, 0)
                        vise.log(string.format("fsd: heli_align_pad -> (%.1f,%.1f,%.1f) off=%.0fm p=%.0f gz=%.1f", bc[1], bc[2], align_z, bc[6], align_pace, bc[3]))
                        return nil
                    end
                    rt.heli_search_cands = nil
                    if engage_land17(me, veh, bc[1], bc[2], bc[3], bc[4], bc[5], bc[6], bc[7], now_ms) then
                        return nil
                    end
                    done_reason = "handoff_blocked"
                end
            end

            local cands = rt.heli_search_cands
            if done_reason == nil and cands ~= nil then
                local checked = 0
                while rt.heli_search_idx <= #cands and checked < HELI_SEARCH_PER_TICK do
                    local c = cands[rt.heli_search_idx]
                    rt.heli_search_idx += 1
                    checked += 1
                    local ok_c, gzc, nzc, sprc, whyc = check_landing_spot(veh, c[1], c[2], rt.heli_search_z)
                    if ok_c then
                        if start_box_check(veh, c[1], c[2], gzc, nzc, sprc, c[3], "search100", now_ms) then
                            return nil
                        end
                        local rej = rt.heli_search_rej
                        vise.log(string.format(
                            "fsd: heli_search_hit off=%.0fm ctr=%s rej(w=%d g=%d slp=%d spr=%d rd=%d occ=%d los=%d box=%d)",
                            c[3], rt.heli_ctr_why, rej.w, rej.g, rej.slp, rej.spr, rej.rd, rej.occ, rej.los, rej.box
                        ))
                        if engage_land17(me, veh, c[1], c[2], gzc, nzc, sprc, c[3], "search100", now_ms) then
                            return nil
                        end
                        done_reason = "handoff_blocked"
                        break
                    else
                        rt.heli_search_rej[whyc] = (rt.heli_search_rej[whyc] or 0) + 1
                    end
                end
                if done_reason == nil and rt.heli_search_idx > #cands then
                    local rej = rt.heli_search_rej
                    vise.log(string.format(
                        "fsd: heli_search_none ctr=%s rej(w=%d g=%d slp=%d spr=%d rd=%d occ=%d los=%d box=%d cap=%d ray=%d) -> hover_handoff",
                        rt.heli_ctr_why, rej.w, rej.g, rej.slp, rej.spr, rej.rd, rej.occ, rej.los, rej.box, rej.cap, rej.ray
                    ))
                    rt.heli_land_phase = "blocked_hover"
                    rt.heli_land_started_ms = now_ms
                    rt.heli_search_cands = nil
                    call_heli_mission(me, veh, rt.heli_search_x, rt.heli_search_y, rt.heli_search_z + 18.0, MISSION_GOTO, 6.0, 12.0, -1.0, 18, 18.0, 0)
                    ph = "blocked_hover"
                end
            elseif done_reason == nil then
                done_reason = "handoff_blocked"
            end
        elseif ph == "align_pad" then
            local hd = math.sqrt((ppx - rt.heli_pad_x) * (ppx - rt.heli_pad_x) + (ppy - rt.heli_pad_y) * (ppy - rt.heli_pad_y))
            local align_timeout = if rt.heli_pad_off > 100.0 then 55000.0 else 35000.0
            if hd <= 18.0 then
                local want_bt, want_bp = 1, 10.0
                if agl <= 48.0 then
                    want_bt, want_bp = 3, 2.0
                elseif agl <= 65.0 then
                    want_bt, want_bp = 2, 6.0
                end
                if want_bt > rt.heli_pad_brake_tier then
                    rt.heli_pad_brake_tier = want_bt
                    call_heli_mission(me, veh, rt.heli_pad_x, rt.heli_pad_y, rt.heli_pad_z + 35.0, MISSION_GOTO, want_bp, 2.0, -1.0, 35, 35.0, 0)
                    vise.log(string.format("fsd: heli_align_brake tier=%d hd=%.1fm spd=%.0fkm/h agl=%.0fm t=%.1fs -> pace=%.1f", want_bt, hd, spd * 3.6, agl, elapsed / 1000.0, want_bp))
                end
            end
            if hd <= 8.0 and spd <= 2.8 and agl <= 45.0 then
                if rt.heli_box_rechecks < 3 and start_box_check(veh, rt.heli_pad_x, rt.heli_pad_y, rt.heli_pad_z, rt.heli_pad_nz, rt.heli_pad_spr, rt.heli_pad_off, rt.heli_pad_src, now_ms, true) then
                    rt.heli_box_rechecks += 1
                    rt.heli_land_phase = "search100"
                    local dz = ppz - rt.heli_pad_z
                    local d_heli = math.sqrt(hd * hd + dz * dz)
                    vise.log(string.format("fsd: heli_align_done hd=%.1fm spd=%.0fkm/h agl=%.0fm t=%.1fs -> stopped_recheck #%d d_heli=%.0fm", hd, spd * 3.6, agl, elapsed / 1000.0, rt.heli_box_rechecks, d_heli))
                    return nil
                end
                vise.log(string.format("fsd: heli_align_done hd=%.1fm spd=%.0fkm/h agl=%.0fm t=%.1fs -> land17", hd, spd * 3.6, agl, elapsed / 1000.0))
                if engage_land17(me, veh, rt.heli_pad_x, rt.heli_pad_y, rt.heli_pad_z, rt.heli_pad_nz, rt.heli_pad_spr, rt.heli_pad_off, rt.heli_pad_src, now_ms) then
                    return nil
                end
                done_reason = "handoff_blocked"
            elseif elapsed >= align_timeout then
                vise.log(string.format("fsd: heli_align_timeout hd=%.1fm spd=%.0fkm/h agl=%.0fm t=%.1fs -> handoff", hd, spd * 3.6, agl, elapsed / 1000.0))
                done_reason = "handoff_timeout"
            end
        elseif ph == "water_hover" or ph == "blocked_hover" then
            if agl <= 19.0 then
                done_reason = if ph == "water_hover" then "handoff_water" else "handoff_blocked"
            elseif elapsed >= HOVER_TIMEOUT_MS then
                done_reason = if ph == "water_hover" then "handoff_water" else "handoff_blocked"
            end
        elseif ph == "land17" then
            local pad_d = math.sqrt((ppx - rt.heli_pad_x) * (ppx - rt.heli_pad_x) + (ppy - rt.heli_pad_y) * (ppy - rt.heli_pad_y))
            if eng_s == "false" and agl > 5.0 then
                vise.log(string.format("fsd: heli_land_abort eng_off agl=%.1fm pad_d=%.1fm spd=%.0fkm/h", agl, pad_d, spd * 3.6))
                done_reason = "handoff_timeout"
            else
                local touching = (not in_air or on_wh) and (agl <= TOUCHDOWN_AGL_M) and (spd <= 2.2) and (pad_d <= 15.0) and (eng_s == "true")
                if touching then
                    if rt.heli_touch_since_ms <= 0.0 then
                        rt.heli_touch_since_ms = now_ms
                    elseif (now_ms - rt.heli_touch_since_ms) >= TOUCHDOWN_HOLD_MS then
                        done_reason = "landed"
                    end
                else
                    rt.heli_touch_since_ms = 0.0
                end
                if done_reason == nil and elapsed >= LAND_TIMEOUT_MS then
                    done_reason = "handoff_timeout"
                end
            end
        else
            done_reason = "handoff_unknown"
        end

        local log_step = if ph == "land17" then 500.0 else 1000.0
        if now_ms >= rt.heli_log_at_ms or done_reason ~= nil then
            rt.heli_log_at_ms = now_ms + log_step
            local hold_ms = if rt.heli_touch_since_ms > 0.0 then (now_ms - rt.heli_touch_since_ms) else 0.0
            vise.log(string.format(
                "fsd: heli_diag ph=%s t=%.1fs agl=%.1fm %.0fkm/h vz=%.1f p=%.0f r=%.0f pos=(%.1f,%.1f) pad_d=%.1fm air=%s whl=%s am=%d eng=%s/%.0f hld=%.0fms done=%s",
                ph, elapsed / 1000.0, agl, spd * 3.6, vz, p, r,
                ppx, ppy,
                math.sqrt((ppx - rt.heli_pad_x) * (ppx - rt.heli_pad_x) + (ppy - rt.heli_pad_y) * (ppy - rt.heli_pad_y)),
                if in_air then "T" else "F", if on_wh then "T" else "F", act_m,
                eng_s, eng_hp, hold_ms, done_reason or "-"
            ))
        end

        if done_reason ~= nil then
            release_ped_block(me)
            if done_reason == "landed" then
                B.try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, false, true, false)
            end
            rt.heli_land_phase = ""
        end
        return done_reason
    end

    local function call_plane_mission(me: string, veh: string, tx: number, ty: number, tz: number, pace: number, radius: number, p9: number): boolean
        return B.try_call(
            "TASK::TASK_PLANE_MISSION",
            "h,h,h,h,v3,i32,f32,f32,f32,i32,v3,v3->",
            me, veh, ZERO_HANDLE, ZERO_HANDLE,
            tx, ty, tz,
            MISSION_GOTO, pace, radius, -1.0, p9,
            0.0, 0.0, 0.0,
            0.0, 0.0, 0.0
        )
    end

    local PLANE_CLIMB_SLOPE = 0.105 -- ~6.0 deg -> ~6.3 m/s at 216 km/h with p9=0 (brisk, zero spiral)
    local PLANE_DESC_SLOPE = 0.068  -- ~3.9 deg -> ~4.2 m/s at 224 km/h glideslope
    local PLANE_END_ALT_M = 100.0   -- target height above REAL ground/water
    local PLANE_HANDOFF_M = 800.0   -- reach 100 m this far BEFORE destination, then fly level until 250 m handoff

    -- Reads real ground/water height under destination (falls back to 0 m sea level when waypoint Z looks stale).
    local function resolve_dest_ground_z(dx: number, dy: number, fallback_z: number): (number, string)
        local is_w, wz = B.water_at(dx, dy, fallback_z)
        if is_w and B.is_finite(wz) then
            return wz, "wz"
        end
        local ok_g, gz = B.probe_ground_z(dx, dy, fallback_z + 120.0)
        if ok_g and B.is_finite(gz) then
            return gz, "gz"
        end
        -- Unstreamed cross-map waypoint: use 0.0? No, keep wp fallback until <= 3200 m when terrain streams in.
        return fallback_z, "wp"
    end

    -- Computes climb / level-cruise / top-of-descent profile so climb, level, and descent finish right at handoff (250 m before dest).
    local function compute_plane_profile(z0: number, target_cruise_z: number, end_z: number, dist_m: number): (number, number, number, number)
        local eff_d = math.max(0.0, dist_m - PLANE_HANDOFF_M)
        local sc = PLANE_CLIMB_SLOPE
        local sd = PLANE_DESC_SLOPE
        local peak_z = (sc * sd * eff_d + sd * z0 + sc * end_z) / (sc + sd)
        local cruise_z = math.max(end_z, math.min(target_cruise_z, peak_z))
        local climb_m = math.max(0.0, (cruise_z - z0) / sc)
        local tod_m = math.max(0.0, (cruise_z - end_z) / sd)
        local level_m = math.max(0.0, eff_d - climb_m - tod_m)
        return cruise_z, climb_m, level_m, tod_m
    end

    local function issue_plane_cruise(me: string, veh: string, dest_x: number, dest_y: number, dest_z: number, pace: number, cruise_alt: number, dest_src: string?): boolean
        B.try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        -- 1.0.2.1 extra BOOL arg: (veh, multiplier, applyToAi) — 1.0 uses default game turbulence
        local ok_tb = B.try_call("VEHICLE::SET_PLANE_TURBULENCE_MULTIPLIER", "h,f32,b->", veh, 1.0, true)
        rt.plane_turb_ok = ok_tb
        rt.plane_gear_retracted = false
        rt.plane_log_at_ms = 0.0

        local g_z, g_src = resolve_dest_ground_z(dest_x, dest_y, dest_z)
        local end_z = g_z + PLANE_END_ALT_M
        local target_cruise_z = math.max(g_z + cruise_alt, end_z + 40.0)
        rt.plane_end_z = end_z
        rt.plane_end_z_src = g_src

        local ok_cp, px, py, pz = B.try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        if ok_cp and B.is_finite(px) and B.is_finite(py) and B.is_finite(pz) then
            local left = math.sqrt((dest_x - px) * (dest_x - px) + (dest_y - py) * (dest_y - py))
            local eff_left = math.max(0.0, left - PLANE_HANDOFF_M)
            local cruise_z, climb_m, level_m, tod_m = compute_plane_profile(pz, target_cruise_z, end_z, left)
            rt.plane_cruise_z = cruise_z
            rt.plane_tod_m = tod_m

            vise.log(string.format(
                "fsd: plane_plan L=%.0fm z0=%.0f cruise_z=%.0f (req=%.0f) end_z=%.0f(%s=%.0f) | climb=%.0fm level=%.0fm desc=%.0fm",
                left, pz, cruise_z, target_cruise_z, end_z, g_src, g_z, climb_m, level_m, tod_m
            ))

            if eff_left <= tod_m and pz > (end_z + 15.0) then
                local inv_l = if left > 1.0 then (1.0 / left) else 0.0
                local ax = dest_x - (dest_x - px) * inv_l * PLANE_HANDOFF_M
                local ay = dest_y - (dest_y - py) * inv_l * PLANE_HANDOFF_M
                rt.plane_phase = "descent"
                rt.plane_step_z = end_z
                local ok_pm = call_plane_mission(me, veh, ax, ay, end_z, pace, 50.0, 0)
                vise.log(string.format("fsd: plane_tod_start L=%.0fm eff=%.0fm z=%.0f -> aim(%.0f,%.0f,%.0f)(%s) p9=0 src=%s pace=%.1f turb=%s ok=%s",
                    left, eff_left, pz, ax, ay, end_z, g_src, dest_src or "reissue", pace, tostring(ok_tb), tostring(ok_pm)))
                return ok_pm
            elseif pz < (cruise_z - 15.0) then
                local aim_z = math.max(cruise_z, pz + left * PLANE_CLIMB_SLOPE)
                rt.plane_phase = "climb"
                rt.plane_step_z = aim_z
                local ok_pm = call_plane_mission(me, veh, dest_x, dest_y, aim_z, pace, 50.0, 0)
                vise.log(string.format("fsd: plane_climb_start -> (%.0f,%.0f,aim=%.0f) cruise_z=%.0f L=%.0fm p9=0 src=%s pace=%.1f turb=%s ok=%s",
                    dest_x, dest_y, aim_z, cruise_z, left, dest_src or "reissue", pace, tostring(ok_tb), tostring(ok_pm)))
                return ok_pm
            end

            rt.plane_phase = "cruise"
            rt.plane_step_z = cruise_z
            local ok_pm = call_plane_mission(me, veh, dest_x, dest_y, cruise_z, pace, 50.0, 0)
            vise.log(string.format("fsd: plane_cruise -> (%.1f,%.1f,%.1f) tod=%.0fm p9=0 src=%s pace=%.1f turb=%s ok=%s",
                dest_x, dest_y, cruise_z, tod_m, dest_src or "reissue", pace, tostring(ok_tb), tostring(ok_pm)))
            return ok_pm
        end

        rt.plane_phase = "cruise"
        rt.plane_cruise_z = target_cruise_z
        rt.plane_step_z = target_cruise_z
        rt.plane_tod_m = math.max(0.0, (target_cruise_z - end_z) / PLANE_DESC_SLOPE)
        local ok_pm = call_plane_mission(me, veh, dest_x, dest_y, target_cruise_z, pace, 50.0, 0)
        vise.log(string.format(
            "fsd: plane_cruise -> (%.1f,%.1f,%.1f) p9=0 src=%s pace=%.1f turb=%s ok=%s",
            dest_x, dest_y, target_cruise_z, dest_src or "reissue", pace, tostring(ok_tb), tostring(ok_pm)
        ))
        return ok_pm
    end

    -- 3-phase flight controller (climb -> level cruise -> top-of-descent to real ground + 100 m at 250 m handoff).
    local function plane_tick(me: string, veh: string, px: number, py: number, pz: number, dest_x: number, dest_y: number, dest_z: number, pace: number, _cruise_alt: number, left: number, now_ms: number)
        local agl, spd, vz, p, r, h, in_air, _on_wh, act_m = read_telemetry(veh, px, py, pz)
        local ok_gs, gstate = B.try_call("VEHICLE::GET_LANDING_GEAR_STATE", "h->i32", veh)
        local gs = if ok_gs and B.is_finite(gstate) then gstate else -1

        if in_air and vz > 1.5 and agl > 8.0 and not rt.plane_gear_retracted and gs ~= 3 then
            rt.plane_gear_retracted = true
            local ok_cg = B.try_call("VEHICLE::CONTROL_LANDING_GEAR", "h,i32->", veh, 3)
            vise.log(string.format("fsd: plane_gear_up agl=%.1fm vz=%.1f prev_gs=%d ok=%s", agl, vz, gs, tostring(ok_cg)))
        end

        -- Once destination streams in (<= 3200 m), refine end_z using real ground/water height.
        if rt.plane_end_z_src == "wp" and left <= 3200.0 then
            local g_z, g_src = resolve_dest_ground_z(dest_x, dest_y, dest_z)
            if g_src ~= "wp" then
                local old_ez = rt.plane_end_z
                rt.plane_end_z = g_z + PLANE_END_ALT_M
                rt.plane_end_z_src = g_src
                vise.log(string.format("fsd: plane_dest_gz L=%.0fm %s=%.1fm end_z %.0f->%.0f", left, g_src, g_z, old_ez, rt.plane_end_z))
                if rt.plane_phase == "descent" then
                    rt.plane_step_z = rt.plane_end_z
                    call_plane_mission(me, veh, dest_x, dest_y, rt.plane_end_z, pace, 50.0, 0)
                end
            end
        end

        local end_z = if rt.plane_end_z > 0.0 then rt.plane_end_z else (dest_z + PLANE_END_ALT_M)
        local eff_left = math.max(0.0, left - PLANE_HANDOFF_M)
        local live_tod = math.max(0.0, (pz - end_z) / PLANE_DESC_SLOPE)

        if rt.plane_phase == "climb" then
            if eff_left <= live_tod and pz > (end_z + 15.0) then
                local inv_l = if left > 1.0 then (1.0 / left) else 0.0
                local ax = dest_x - (dest_x - px) * inv_l * PLANE_HANDOFF_M
                local ay = dest_y - (dest_y - py) * inv_l * PLANE_HANDOFF_M
                rt.plane_phase = "descent"
                rt.plane_step_z = end_z
                rt.plane_tod_m = live_tod
                local ok_td = call_plane_mission(me, veh, ax, ay, end_z, pace, 50.0, 0)
                vise.log(string.format("fsd: plane_tod_start from=climb L=%.0fm eff=%.0fm tod=%.0fm z=%.0f -> aim(%.0f,%.0f,%.0f)(%s) ok=%s", left, eff_left, live_tod, pz, ax, ay, end_z, rt.plane_end_z_src, tostring(ok_td)))
            elseif pz >= (rt.plane_cruise_z - 10.0) then
                rt.plane_phase = "cruise"
                rt.plane_step_z = rt.plane_cruise_z
                rt.plane_tod_m = math.max(0.0, (rt.plane_cruise_z - end_z) / PLANE_DESC_SLOPE)
                local ok_cr = call_plane_mission(me, veh, dest_x, dest_y, rt.plane_cruise_z, pace, 50.0, 0)
                vise.log(string.format("fsd: plane_level_off z=%.0f cruise_z=%.0f L=%.0fm tod=%.0fm p9=0 pace=%.1f ok=%s",
                    pz, rt.plane_cruise_z, left, rt.plane_tod_m, pace, tostring(ok_cr)))
            end
        elseif rt.plane_phase == "cruise" then
            if eff_left <= live_tod and pz > (end_z + 15.0) then
                local inv_l = if left > 1.0 then (1.0 / left) else 0.0
                local ax = dest_x - (dest_x - px) * inv_l * PLANE_HANDOFF_M
                local ay = dest_y - (dest_y - py) * inv_l * PLANE_HANDOFF_M
                rt.plane_phase = "descent"
                rt.plane_step_z = end_z
                rt.plane_tod_m = live_tod
                local ok_td = call_plane_mission(me, veh, ax, ay, end_z, pace, 50.0, 0)
                vise.log(string.format("fsd: plane_tod_start from=cruise L=%.0fm eff=%.0fm tod=%.0fm z=%.0f -> aim(%.0f,%.0f,%.0f)(%s) ok=%s", left, eff_left, live_tod, pz, ax, ay, end_z, rt.plane_end_z_src, tostring(ok_td)))
            end
        elseif rt.plane_phase == "descent" then
            if pz <= (end_z + 10.0) or left <= (PLANE_HANDOFF_M + 80.0) then
                rt.plane_phase = "final"
                rt.plane_step_z = end_z
                local ok_fn = call_plane_mission(me, veh, dest_x, dest_y, end_z, pace, 50.0, 0)
                vise.log(string.format("fsd: plane_final_level L=%.0fm z=%.0f -> end_z=%.0f(%s) ok=%s", left, pz, end_z, rt.plane_end_z_src, tostring(ok_fn)))
            end
        end

        if now_ms >= rt.plane_log_at_ms then
            rt.plane_log_at_ms = now_ms + 1000.0
            vise.log(string.format(
                "fsd: plane_diag ph=%s L=%.0fm tod=%.0fm z=%.0f tz=%.0f ez=%.0f(%s) agl=%.0fm %.0fkm/h vz=%.1f p=%.0f r=%.0f h=%.0f gs=%d am=%d tb=%s",
                rt.plane_phase, left, live_tod, pz, rt.plane_step_z, end_z, rt.plane_end_z_src, agl, spd * 3.6, vz, p, r, h, gs, act_m,
                if rt.plane_turb_ok then "T" else "F"
            ))
        end
    end

    return {
        reset = reset,
        issue_heli_cruise = issue_heli_cruise,
        heli_tick = heli_tick,
        start_heli_land = start_heli_land,
        heli_land_tick = heli_land_tick,
        issue_plane_cruise = issue_plane_cruise,
        plane_tick = plane_tick,
    }
end

return M
