-- Coil FSD v2.2.0 — Standalone Full Self-Driving script for GTA VI 1.0.2.1 (VISE Luau)
-- Pairs with plugins/fsd-radar.asi ("fsd:radar", "fsd:hud", "fsd:toast", "fsd:cmd").
--
-- Attribution:
--   * Driving-math helpers (clamp/fade/across_along/wet_factor/hold_power/step_autodrive)
--     and base steadying concept adapted from mirrox1337/better-driving (MIT).
--   * Heli/plane mission profiles, boat openWater/waterNear snapping, stuck.Watch model,
--     gps_line bend-speed & wrong-way route penalty, and user-triggered trip skip adapted
--     from Polaris / EraSoftware/AutoDriveUnlocked (MIT).
--
-- Scope (pure FSD only — no manual steadying, manual speed limit, power boost, sturdy,
-- bulletproof tyres, seatbelt, or vise-menu dependency):
--   * GPS-route Autodrive: Street (100%), Cruise (+25%), Fast (+55%), Race (no limit)
--   * Fast/Race passing toggle (0x10903E vs calm 0x109037), Race radar-checked oncoming (0x200), NPC blinker latch
--   * Curve / guardrail / narrow-median oncoming & asphalt filters, corner push
--   * Automatic turn signals, anticipatory turn braking, kinematic queue stopping
--   * Targeted traffic-light & rear reverse guard, garage-friendly arrival parking
--   * FSD-only anti-drift steadying (cars full, bikes half, auto-off on exit/park)
--   * Boat navigation (SAIL_TO_COORD flags=15 + water snapping), Heli & Plane autopilot
--   * Differentiated stuck.Watch, optional user-only trip skip, pause detection, clean unload
--   * Live EN/ES UI state & optional Coil FSD-style toasts + in-game rebindable inputs

local B = {
    BIKE_SHARE = 0.5,
}

local HANDBRAKE_KEY = "0x00000000281E61A5"
local ZERO_U64 = "0x0000000000000000"
local ZERO_HANDLE = string.rep("\0", 16)
local CRUISE_STYLE = 786603 -- obeys lights, goes around other cars (legacy GTA V mask)
local AUTOPILOT_MISSION = 1 -- Stage 1: drive to coord (actually reaches waypoint)
local AUTOPILOT_STOP_RANGE = 10.0
local PARK_STYLE = "0x0000000000109034" -- Stage 2: native auto-park style
local PARK_MISSION = 5 -- Stage 2: native pull-over / park mission
local PARK_TRIGGER_DIST = 28.0 -- meters from waypoint to switch from driving to parking
local PARK_SPEED = 8.0 -- m/s (~29 km/h) while parking
-- Kerosene 1.0.2.1 GPS-route cruise flag + recovery constants
local K_GPS_ROUTE = 0x4000000 -- TASK_VEHICLE_DRIVE_WANDER flag that follows the player's active GPS route
local BOAT_MISSION_GOTO = 4
local AP_BOAT_ARRIVE_DIST = 25.0
local AP_SLOW_ZONE_DIST = 80.0
local AP_SLOW_ZONE_SPEED = 11.1 -- ~40 km/h
local AP_RETARGET_DIST = 25.0
local AP_NO_PROGRESS_S = 90.0 -- extra margin for long GPS highway detours
local AP_PROGRESS_STEP = 25.0
local AP_PAST_END_DIST = 40.0
local AP_CHECK_INTERVAL_MS = 250.0
local ROAD_SEARCH_RADII = { 10.0, 22.0, 38.0, 60.0, 90.0 }
local ROAD_SEARCH_DIRS = 8

-- Coil FSD v2.0.0 constants & helpers (single local table to stay well under Luau's 200-local limit).
-- Adapted from Polaris / EraSoftware/AutoDriveUnlocked (MIT).
local V2: { [string]: any } = {
    HELI_SPEEDS = { 30.6, 44.4, 58.3, 66.7 }, -- 110, 160, 210, 240 km/h
    PLANE_SPEEDS = { 61.1, 83.3, 105.6, 125.0 }, -- 220, 300, 380, 450 km/h
    MODE_NAMES_HELI = { "Heli 110 km/h", "Heli 160 km/h", "Heli 210 km/h", "Heli 240 km/h" },
    MODE_NAMES_PLANE = { "Plane 220 km/h", "Plane 300 km/h", "Plane 380 km/h", "Plane 450 km/h" },
    HELI_ARRIVE_DIST = 60.0,
    PLANE_ARRIVE_DIST = 250.0,
    HELI_CRUISE_ALT = 80.0,
    HELI_ALT_PRESETS = { 40.0, 80.0, 130.0, 200.0 },
    PLANE_CRUISE_ALT = 200.0,
    HELI_LAND_TIMEOUT_MS = 45000.0,
    MISSION_GOTO = 4,
    MISSION_LAND = 20,
    PLANE_MIN_AIRBORNE_M = 15.0,
    WATER_RADII = { 25.0, 50.0, 90.0, 140.0, 200.0, 300.0, 450.0, 700.0 },
    WATER_DIRS = 12,
    WATER_FIND_DIST = 900.0,
    WATER_OPEN_OFFSET = 12.0,
    STUCK_FASTEST = { first = 3.5, again = 4.0, back_up = 6.5, back_up_again = 10.0, give_up = 15.0 },
    STUCK_CALM = { first = 4.0, again = 5.5, back_up = 8.0, back_up_again = 11.5, give_up = 16.0 },
    STUCK_SLOW = { first = 25.0, again = 25.0, back_up = 50.0, back_up_again = 75.0, give_up = 125.0 },
    STUCK_SOMEWHERE = 6.0,
    STUCK_MOVES = 4.0,
    STUCK_STANDS = 1.0,
    STUCK_TURNS = 0.35,
    STUCK_TURNS_FOR = 1.5,
    STUCK_PATIENCE = 90.0,
    STUCK_QUEUE = 25.0,
    STUCK_BACK_AND_FORTH = 6.0,
    BEND_CUTS = 0.4,
    BEND_BEFORE = 10.0,
    BEND_REACHES = { 1, 2, 3, 4, 6, 8 },
    BEND_GRIP_CAR = 10.5,
    BEND_GRIP_BIKE = 8.0,
    EASE_DECEL = 3.5,
    EASE_FOR_MS = 2500.0,
    CAR_PROFILES_MAX = 48,
    CAR_SAVE_EVERY_MS = 30000.0,
    car_profiles = {},
    car_profiles_loaded = false,
    car_profiles_dirty = false,
    car_profiles_saved_ms = 0.0,
    car_active_key = nil,
    car_last_brake_cmd = 0.0,
    antidrift_at_ms = -10000.0,
    gz_buf = buffer.create(4),
    gn_buf = buffer.create(16),
    car_feel = {
        was_v = -1.0,
        gained = 0.0,
        shock = 0.0,
        brake_held = 0.0,
        accel_held = 0.0,
        wide_held = 0.0,
        prev_fx = nil,
        prev_fy = nil,
        turn_rate = 0.0,
    },
    esc = {
        phase = "idle", -- "idle" | "wait_clear" | "reverse" | "pull_out" | "merge_back"
        still_ms = 0.0,
        started_ms = 0.0,
        wait_started_ms = 0.0,
        wait_check_at_ms = 0.0,
        cd_until_ms = 0.0,
        log_at_ms = 0.0,
        dir = 0, -- 1 = left, -1 = right
        is_oncoming = false,
        ox = 0.0,
        oy = 0.0,
        fx = 1.0,
        fy = 0.0,
        start_hdg = 0.0,
        obs_x = 0.0,
        obs_y = 0.0,
        obs_clear = 11.0,
        ag_init = 0.0,
        ml_init = 4.8,
        mw_init = 2.0,
        aw_init = 2.0,
        rev_need = 2.6,
        target_lat = 3.6,
        prog_x = 0.0,
        prog_y = 0.0,
        prog_at_ms = 0.0,
        resume_boost_until_ms = 0.0,
        resume_boost_onc = false,
        paused_abort = false,
        tries = 0,
    },
}

-- ---- pure helpers / driving rules --------------------------------------------------------------------------
local function clamp(v: number, lo: number, hi: number): number
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

local function is_finite(v: any): boolean
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- From 1 at `full` and below to 0 at `none` and above.
local function fade(v: number, full: number, none: number): number
    return clamp((none - v) / (none - full), 0.0, 1.0)
end

-- Vehicle speed across itself (positive = right) and along itself, from world velocity & forward vector.
local function across_along(vx: number, vy: number, vz: number, ax: number, ay: number, az: number): (number, number)
    local flat = math.max(1e-3, math.sqrt(ax * ax + ay * ay))
    return (vx * ay - vy * ax) / flat, vx * ax + vy * ay + vz * az
end

-- Checks whether a velocity vector agrees with ENTITY::GET_ENTITY_SPEED within 20%.
local function believable(vx: number, vy: number, vz: number, speed: number): boolean
    local whole = math.sqrt(vx * vx + vy * vy + vz * vz)
    return is_finite(whole) and is_finite(speed) and math.abs(whole - speed) <= 0.2 * math.max(speed, 1.0)
end

local function wet_factor(rain: number): number
    return 1.0 + 0.5 * (if is_finite(rain) then clamp(rain, 0.0, 1.0) else 0.0)
end

-- Fraction of engine power (0.05..1.0) kept to hold the road's speed limit on part throttle.
local function hold_power(setting: number, limit: number, speed: number, throttle: number): number
    if setting <= 1 or throttle >= 0.9 or not is_finite(speed) or not is_finite(limit) or limit < 5.0 or limit > 60.0 then
        return 1.0
    end
    return clamp((limit - speed) / 3.0, 0.05, 1.0)
end

-- Autodrive state machine: 0 off, 1 cruising, 2 to waypoint.
local function step_autodrive(mode: number, req: number?, in_vehicle: boolean, brake: boolean, waypoint: boolean): (number, string?)
    if req ~= nil then
        if req == mode then
            return 0, "Autodrive off"
        end
        if not in_vehicle then
            return mode, "Get in a vehicle first"
        end
        if req == 2 and not waypoint then
            return mode, "No waypoint set"
        end
        if req == 2 then
            return 2, "Autodrive: to waypoint (brake to take over)"
        end
        return 1, "Autodrive: cruising (brake to take over)"
    end
    if mode == 0 or not in_vehicle then
        return 0, nil
    end
    if brake then
        return 0, "Autodrive off: you have the wheel"
    end
    if mode == 2 and not waypoint then
        return 0, nil
    end
    return mode, nil
end

-- ---- persistent settings (vise.storage) --------------------------------------------------------------------
local function load_bool(key: string, fallback: boolean): boolean
    local v = vise.storage.get(key)
    return if type(v) == "boolean" then v else fallback
end

local function load_idx(key: string, fallback: number, max_val: number): number
    local v = vise.storage.get(key)
    if is_finite(v) then
        return clamp(math.floor(v), 1, max_val)
    end
    return fallback
end

local function load_num(key: string, fallback: number, lo: number, hi: number): number
    local v = vise.storage.get(key)
    if is_finite(v) then
        return clamp(math.floor(v), lo, hi)
    end
    return fallback
end

local function load_str(key: string, fallback: string): string
    local v = vise.storage.get(key)
    if type(v) == "string" and #v > 0 and #v <= 32 then
        return v
    end
    return fallback
end

local cfg = {
    on = load_bool("on", true),
    default_mode = load_idx("default_mode", 1, 4), -- Street (100%)
    overtake = load_bool("overtake", true),
    antidrift = load_bool("antidrift", true),
    blinkers = load_bool("blinkers", true),
    notifications = load_bool("notifications", true), -- ON by default
    debug_log = load_bool("debug_log", false), -- OFF by default
    language = load_str("language", "en"), -- "en" | "es"
    kb_start_vk = load_num("kb_start_vk", 0x61, 1, 255), -- Numpad 1
    kb_cancel_gas_vk = load_num("kb_cancel_gas_vk", 0x57, 1, 255), -- W
    kb_cancel_brake_vk = load_num("kb_cancel_brake_vk", 0x53, 1, 255), -- S
    pad_mod = load_str("pad_mod", "LB"),
    pad_prev = load_str("pad_prev", "DPAD_LEFT"),
    pad_next = load_str("pad_next", "DPAD_RIGHT"),
    pad_cancel_brake = load_str("pad_cancel_brake", "LT"),
    pad_cancel_gas = load_str("pad_cancel_gas", "RT"),
    menu_vk = load_num("menu_vk", 0x70, 1, 255), -- F1
    widget_enabled = load_bool("widget_enabled", true),
    widget_always = load_bool("widget_always", false), -- Show widget in vehicle even with no mode active
    widget_x = (function() local v = vise.storage.get("widget_x"); return if is_finite(v) then v else -1.0 end)(),
    widget_y = (function() local v = vise.storage.get("widget_y"); return if is_finite(v) then v else -1.0 end)(),
    widget_scale = (function() local v = vise.storage.get("widget_scale"); return if is_finite(v) then clamp(v, 0.75, 1.25) else 1.0 end)(),
    glass_alpha = (function() local v = vise.storage.get("glass_alpha"); return if is_finite(v) then clamp(v, 0.55, 0.98) else 0.80 end)(),
    gps_curves = load_bool("gps_curves", true), -- Real GPS road curve in 3D mini-widget
    minimap_dots = load_bool("minimap_dots", false), -- Real radar car blips on GTA minimap
    heli_alt = load_num("heli_alt", 80, 30, 350), -- Helicopter cruise altitude above target (m)
}

local function save_cfg()
    vise.storage.set("on", cfg.on)
    vise.storage.set("default_mode", cfg.default_mode)
    vise.storage.set("overtake", cfg.overtake)
    vise.storage.set("antidrift", cfg.antidrift)
    vise.storage.set("blinkers", cfg.blinkers)
    vise.storage.set("notifications", cfg.notifications)
    vise.storage.set("debug_log", cfg.debug_log)
    vise.storage.set("language", cfg.language)
    vise.storage.set("kb_start_vk", cfg.kb_start_vk)
    vise.storage.set("kb_cancel_gas_vk", cfg.kb_cancel_gas_vk)
    vise.storage.set("kb_cancel_brake_vk", cfg.kb_cancel_brake_vk)
    vise.storage.set("pad_mod", cfg.pad_mod)
    vise.storage.set("pad_prev", cfg.pad_prev)
    vise.storage.set("pad_next", cfg.pad_next)
    vise.storage.set("pad_cancel_brake", cfg.pad_cancel_brake)
    vise.storage.set("pad_cancel_gas", cfg.pad_cancel_gas)
    vise.storage.set("menu_vk", cfg.menu_vk)
    vise.storage.set("widget_enabled", cfg.widget_enabled)
    vise.storage.set("widget_always", cfg.widget_always)
    vise.storage.set("widget_x", cfg.widget_x)
    vise.storage.set("widget_y", cfg.widget_y)
    vise.storage.set("widget_scale", cfg.widget_scale)
    vise.storage.set("glass_alpha", cfg.glass_alpha)
    vise.storage.set("gps_curves", cfg.gps_curves)
    vise.storage.set("minimap_dots", cfg.minimap_dots)
    vise.storage.set("heli_alt", cfg.heli_alt)
end

-- ---- Coil FSD-style toast notification (emitted to fsd-radar.asi when enabled) -----------------------------
local now_ms = 0.0
local ui_panel_open = false
local ui_poll_panel_keys = function() end
local ui_update_visuals = function() end
local ui_hud_emit_at_ms = 0.0
local ui_status_id = "off"
local ui_last_speed_kmh = 0.0
local ui_last_limit_kmh = 0.0
local ui_last_gap_m = 999.0
local ui_last_dest_left_m = -1.0
local ui_oncoming_wait_until_ms = 0.0
local ui_at_red_light = false

local function emit_event(name: string, payload: { [string]: any })
    if vise.events ~= nil and type(vise.events.emit) == "function" then
        pcall(vise.events.emit, name, payload)
    end
end

local ui_toast_title: string? = nil
local ui_toast_sub = ""
local ui_toast_color = "blue"
local ui_toast_until_ms = 0.0

-- ---- safe native wrapper (logs once and skips on failure) --------------------------------------------------
local missing: { [string]: boolean } = {}

local function try_call(name: string, sig: string, ...: any): (boolean, any, any, any)
    if missing[name] then
        return false, nil, nil, nil
    end
    local ok, r1, r2, r3 = pcall(vise.native.call, name, sig, ...)
    if ok then
        return true, r1, r2, r3
    end
    missing[name] = true
    vise.log("fsd: skipping " .. name .. " (" .. sig .. "): " .. tostring(r1))
    return false, nil, nil, nil
end

local out_buf = buffer.create(16)

local function read_control(veh: string, key_hex: string): number?
    if missing["VEHICLE::_TRY_GET_VEHICLE_CONTROL_INPUT_VALUE"] then
        return nil
    end
    buffer.writef32(out_buf, 0, 0.0)
    local ok, yes = try_call("VEHICLE::_TRY_GET_VEHICLE_CONTROL_INPUT_VALUE", "h,u64,buf->b", veh, key_hex, out_buf)
    if not ok or yes ~= true then
        return nil
    end
    local value = buffer.readf32(out_buf, 0)
    if not is_finite(value) then
        return nil
    end
    return clamp(value, 0.0, 1.0)
end

local function pad_axis(name: string): number
    if vise.input == nil or vise.input.pad_axis == nil then
        return 0.0
    end
    local ok, v = pcall(vise.input.pad_axis, name)
    if ok and is_finite(v) then
        return clamp(v, 0.0, 1.0)
    end
    return 0.0
end

local function pad_down(name: string): boolean
    if vise.input == nil or vise.input.pad_is_down == nil then
        return false
    end
    local ok, down = pcall(vise.input.pad_is_down, name)
    return ok and down == true
end

local prev_pad: { [string]: boolean } = {}
local function pad_pressed(name: string): boolean
    local is_down = pad_down(name)
    local was_down = prev_pad[name] == true
    prev_pad[name] = is_down
    return is_down and not was_down
end

local function key_down(name: string): boolean
    if vise.input == nil or vise.input.is_down == nil then
        return false
    end
    local ok, down = pcall(vise.input.is_down, name)
    return ok and down == true
end

local prev_vk: { [number]: boolean } = {}
local function vk_just_pressed(vk: number): boolean
    if vise.input == nil or vise.input.is_key_down == nil then
        return false
    end
    local ok, down = pcall(vise.input.is_key_down, vk)
    local is_down = ok and down == true
    local was_down = prev_vk[vk] == true
    prev_vk[vk] = is_down
    return is_down and not was_down
end

-- Returns 1 = car/quad, 2 = motorcycle, 3 = boat/jetski, 4 = heli, 5 = plane, 0 = other (bicycles, trains)
local function kind_of(me: string, veh: string): number
    local ok_m, model_u64 = try_call("ENTITY::GET_ENTITY_MODEL", "h->u64", veh)
    if ok_m and type(model_u64) == "string" and #model_u64 > 2 then
        -- Check aircraft & trains first (adapted from EraSoftware/AutoDriveUnlocked, MIT).
        local ok_he, is_heli = try_call("VEHICLE::IS_THIS_MODEL_A_HELI", "u64->b", model_u64)
        if ok_he and is_heli == true then
            return 4
        end
        local ok_pl, is_plane = try_call("VEHICLE::IS_THIS_MODEL_A_PLANE", "u64->b", model_u64)
        if ok_pl and is_plane == true then
            return 5
        end
        local ok_tr, is_train = try_call("VEHICLE::IS_THIS_MODEL_A_TRAIN", "u64->b", model_u64)
        if ok_tr and is_train == true then
            return 0
        end
        local ok_boat, is_boat = try_call("VEHICLE::IS_THIS_MODEL_A_BOAT", "u64->b", model_u64)
        if ok_boat and is_boat == true then
            return 3
        end
        local ok_js, is_js = try_call("VEHICLE::_IS_THIS_MODEL_A_JETSKI", "u64->b", model_u64)
        if ok_js and is_js == true then
            return 3
        end
        local ok_car, is_car = try_call("VEHICLE::IS_THIS_MODEL_A_CAR", "u64->b", model_u64)
        if ok_car then
            if is_car == true then
                return 1
            end
            local ok_q, is_quad = try_call("VEHICLE::IS_THIS_MODEL_A_QUADBIKE", "u64->b", model_u64)
            if ok_q and is_quad == true then
                return 1
            end
            local ok_b, is_bike = try_call("VEHICLE::IS_THIS_MODEL_A_BIKE", "u64->b", model_u64)
            if ok_b and is_bike == true then
                local ok_bc, is_bicycle = try_call("VEHICLE::IS_THIS_MODEL_A_BICYCLE", "u64->b", model_u64)
                if not (ok_bc and is_bicycle == true) then
                    return 2
                end
            end
            return 0
        end
    end
    local ok_ob, on_bike = try_call("PED::IS_PED_ON_ANY_BIKE", "h->b", me)
    return if ok_ob and on_bike == true then 2 else 1
end

-- ---- runtime state -----------------------------------------------------------------------------------------
local state = {
    car = nil :: string?,
    powered = false,
    kind = 0,
    auto = 0,
    at_x = nil :: number?,
    at_y = nil :: number?,
    at_z = nil :: number?,
    helped = 0,
    peak = 0.0,
    summary_at = 60000.0,
    rest_until = 0.0,
    -- Shared IPC/UI/driving fields (kept on state to stay well under Luau's 200-local limit)
    gps = nil :: { [string]: any }?,
    gps_at_ms = -10000.0,
    gps_pending_since_ms = -1.0,
    ui_braking = false,
    ui_toast_from_ms = 0.0,
    lim_tick_ms = -1.0,
    lim_raw = -1.0,
    lim_smooth = -1.0,
    lim_drop_at_ms = -1.0,
    hold_refresh_cd_ms = 0.0,
    hold_low_since_ms = -1.0,
    hold_used_onc = false,
    stuck_reissue_cd_ms = 0.0,
    -- v2.0.0 air, boat, stuck.Watch, and ease-decel state
    alt_m = 0.0,
    hdg_deg = 0.0,
    wp_active = false,
    air_landing = false,
    last_overtake_cfg = nil :: boolean?,
    air_land_stage = 0,
    air_land_started_ms = 0.0,
    boat_x_hold_ms = 0.0,
    boat_find_water = false,
    water_buf = buffer.create(4),
    prev_road_cap = -1.0,
    ease_drop_until_ms = 0.0,
    stuck = {
        x = 0.0,
        y = 0.0,
        hdg = 0.0,
        last_s = 0.0,
        turned_s = -1e9,
        waited = 0.0,
        nowhere = 0.0,
        queued = 0.0,
        step = 0,
        known = false,
        began = true,
    },
}

local function emit_toast(title: string, sub: string, color_id: string?, duration_ms: number?, force: boolean?)
    if not cfg.notifications and not force then
        return
    end
    ui_toast_title = title
    ui_toast_sub = sub
    ui_toast_color = color_id or "blue"
    ui_toast_until_ms = now_ms + (duration_ms or 2400.0)
    ;(state :: any).ui_toast_from_ms = now_ms
end

local function notify(msg: string, duration_ms: number?)
    vise.log("fsd: " .. msg)
    emit_toast("Coil FSD", msg, "blue", duration_ms or 2200.0, false)
end

local rt = {
    ap_corner_push_active = false,
    ap_corner_push_since_ms = -1.0,
    ap_corner_push_until_ms = 0.0,
    ap_corner_push_cd_ms = 0.0,
    ap_near_turn_at_ms = 0.0,
    ap_near_turn_dir = 0,
    ap_near_turn_angle = 0.0,
    ap_exit_check_at_ms = 0.0,
    ap_exit_dir = 0,
    ap_exit_angle = 0.0,
    ap_exit_dist = 999.0,
    ap_last_oncoming_left_ms = -20000.0,
    ap_last_oncoming_right_ms = -20000.0,
    ap_ab_val = 0.0,
    ap_ab_until_ms = 0.0,
    ap_lb_val = 0.0,
    ap_lb_until_ms = 0.0,
    ap_rb_val = 0.0,
    ap_rb_until_ms = 0.0,
    ap_overtake_ready_side = 0,
    ap_overtake_ready_since_ms = -1.0,
    ap_hold_log_at_ms = 0.0,
    ap_onc_ignore_log_ms = 0.0,
    ap_near_stop_since_ms = -1.0,
    was_game_paused = false,
    last_game_timer_ms = -1,
    same_game_timer_s = 0.0,
    ap_last_cruise_pace = -1.0,
    ap_cruise_sync_at_ms = 0.0,
    ap_light_guard_until_ms = 0.0,
    ap_tl_still_since_ms = -1.0,
    ap_hit_until_ms = 0.0,
    ap_rev_log_at_ms = 0.0,
}

local ask: number? = nil
local ap_check_at = 0.0 -- one-shot autopilot state log ~1s after starting
local ap_wp_x: number?, ap_wp_y: number?, ap_wp_z: number? = nil, nil, nil
local ap_dest_x: number?, ap_dest_y: number?, ap_dest_z: number? = nil, nil, nil
local ap_parking = false
local ap_park_started_at = 0.0
local ap_park_force_stop = false
local ap_pace_changed = false -- live speed/style update (or re-issue when needed)
local ap_prev_fx: number?, ap_prev_fy: number? = nil, nil -- previous forward vec for corner turn-rate detection
-- Kerosene autodrive runtime state (GPS route, stuck recovery, lost-way recovery)
local ap_using_gps = false -- true while running TASK_VEHICLE_DRIVE_WANDER with K_GPS_ROUTE
local ap_slow_zone = false -- true once cruise speed has been lowered inside AP_SLOW_ZONE_DIST
local ap_check_next_ms = 0.0
local ap_still_since_ms = -1.0
local ap_closest_dist = math.huge
local ap_progress_ref = math.huge
local ap_no_progress_s = 0.0
local ap_progress_at_ms = 0.0
-- Arrival braking ramp (before handing off to parking at 28 m)
local AP_APPROACH_DIST = 120.0 -- start slowing down at 120 m from waypoint
local AP_HANDOFF_SPEED = 12.0 -- target ~43 km/h at 28 m parking trigger
-- Autodrive speed modes on Numpad 1 / LB+D-pad L/R:
--   1 = Street (exact road limit & stops at lights)
--   2 = Cruise (+25% over road limit, stops at lights, avoids cars/peds)
--   3 = Fast   (+55% over road limit, ignores lights, avoids cars)
--   4 = Race   (no limit, 60 m/s target, rushed, avoids cars)
local ap_speed_mode = cfg.default_mode
local AP_MODE_NAMES = { "Street (limit)", "Cruise (+25%)", "Fast (+55%)", "Race (no limit)" }
local AP_MODE_SPEEDS = { 35.0, 44.0, 54.0, 60.0 }
local AP_MODE_NO_LIMIT = { false, true, true, true }
local AP_GPS_STYLES = { 0x104083, 0x1090B7, 0x109037, 0x109037 } -- Calm base styles; ap_base_gps_style() enables 0x10903E for Fast/Race when cfg.overtake is ON

-- Option B base GPS style: Street (1) and Cruise (2) stay unchanged; Fast (3) and Race (4)
-- follow cfg.overtake (ON = 0x10903E wait-behind OFF + steer-around-stopped ON; OFF = 0x109037 calm).
local function ap_base_gps_style(mode: number): number
    if mode == 3 or mode == 4 then
        return if cfg.overtake then 0x10903E else 0x109037
    end
    return AP_GPS_STYLES[mode] or CRUISE_STYLE
end
local AP_MODE_AGGR = { 0.0, 0.3, 1.0, 1.0 } -- PED::SET_DRIVER_AGGRESSIVENESS per mode (Fast/Race dynamically drop to 0.60 in sharp curves)
local AP_MODE_LIMIT_MULT = { 1.0, 1.25, 1.55, nil :: number? } -- multiplier over live road speed limit (nil = Race unlimited)
local AP_MODE_MIN_BASE = { 0.0, 13.4, 15.6, 0.0 } -- floor (m/s) against 10 mph parking/ramp segment glitches in Cruise/Fast

local function read_road_limit_cached(veh: string?): number
    local st: any = state
    if veh == nil then
        return -1.0
    end
    if st.lim_tick_ms == now_ms then
        return st.lim_smooth
    end
    st.lim_tick_ms = now_ms
    local ok_lim, lim = try_call("VEHICLE::_GET_SEGMENT_SPEED_LIMIT_FOR_VEHICLE", "h,b->f32", veh, false)
    local raw = if ok_lim and is_finite(lim) and lim >= 4.0 and lim <= 55.0 then lim else -1.0
    st.lim_raw = raw
    if raw < 0.0 then
        st.lim_smooth = -1.0
        st.lim_drop_at_ms = -1.0
        return -1.0
    end
    -- Spike filter: hold previous limit for 0.8 s on sudden >50% drops (parking-lot/ramp glitches).
    if st.lim_smooth > 1.0 and raw < st.lim_smooth * 0.50 then
        if st.lim_drop_at_ms < 0.0 then
            st.lim_drop_at_ms = now_ms
            return st.lim_smooth
        elseif (now_ms - st.lim_drop_at_ms) < 800.0 then
            return st.lim_smooth
        end
    end
    st.lim_drop_at_ms = -1.0
    st.lim_smooth = raw
    return raw
end

local function ap_road_cap_for(veh: string?, mode: number): number?
    local mult = AP_MODE_LIMIT_MULT[mode]
    if mult == nil or state.kind >= 3 then
        return nil
    end
    local base = 20.0 -- 45 mph fallback when road segment limit is unavailable
    local lim = read_road_limit_cached(veh)
    if lim >= 4.0 then
        base = math.max(lim, AP_MODE_MIN_BASE[mode] or 0.0)
    end
    return clamp(base * mult, 5.5, 58.0)
end

local function ap_live_pace(veh: string?, mode: number): number
    if state.kind == 4 then
        return V2.HELI_SPEEDS[mode] or 44.4
    elseif state.kind == 5 then
        return V2.PLANE_SPEEDS[mode] or 83.3
    end
    local pace = AP_MODE_SPEEDS[mode] or 35.0
    if state.kind ~= 3 then
        local cap = ap_road_cap_for(veh, mode)
        if cap ~= nil then
            pace = clamp(cap, 5.5, 58.0)
        end
    end
    if ap_slow_zone and pace > AP_SLOW_ZONE_SPEED then
        return AP_SLOW_ZONE_SPEED
    end
    return pace
end

-- v2.0.0 helper methods attached to V2 (adapted from Polaris / EraSoftware/AutoDriveUnlocked, MIT).
V2.mode_label = function(kind: number, mode: number): string
    if kind == 3 then
        return "Boat mode"
    elseif kind == 4 then
        return V2.MODE_NAMES_HELI[mode] or "Heli mode"
    elseif kind == 5 then
        return V2.MODE_NAMES_PLANE[mode] or "Plane mode"
    end
    return AP_MODE_NAMES[mode] or "Street (limit)"
end

V2.angle_diff = function(a: number, b: number): number
    local d = (a - b) % (math.pi * 2.0)
    if d > math.pi then
        d -= math.pi * 2.0
    end
    return d
end

V2.heading_deg = function(veh: string): number
    local ok_h, h = try_call("ENTITY::GET_ENTITY_HEADING", "h->f32", veh)
    if ok_h and is_finite(h) then
        -- GTA VI 1.0.2.1 ABI returns heading in radians (see vehicle_helpers.luau).
        return ((math.deg(h) % 360.0) + 360.0) % 360.0
    end
    local ok_f, fx, fy = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    if ok_f and is_finite(fx) and is_finite(fy) and (fx * fx + fy * fy) > 1e-4 then
        return (math.deg(math.atan2(-fx, fy)) + 360.0) % 360.0
    end
    return 0.0
end

V2.height_agl = function(veh: string, pz: number, px: number?, py: number?): number
    local ok_agl, agl = try_call("ENTITY::GET_ENTITY_HEIGHT_ABOVE_GROUND", "h,b->f32", veh, true)
    if ok_agl and is_finite(agl) and agl >= -5.0 and agl < 15000.0 then
        return math.max(0.0, agl)
    end
    if px ~= nil and py ~= nil then
        local ok_hz, gz = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", px, py)
        if ok_hz and is_finite(gz) and gz > -200.0 and gz < 3000.0 then
            return math.max(0.0, pz - gz)
        end
    end
    return math.max(0.0, pz)
end

-- Exact ground Z + surface normal probe from probe_z downward (never hits building roofs above probe_z).
V2.probe_ground_z = function(x: number, y: number, probe_z: number): (boolean, number, number)
    if missing["MISC::GET_GROUND_Z_AND_NORMAL_FOR_3D_COORD"] then
        return false, 0.0, 1.0
    end
    buffer.writef32(V2.gz_buf, 0, -9999.0)
    buffer.writef32(V2.gn_buf, 0, 0.0)
    buffer.writef32(V2.gn_buf, 4, 0.0)
    buffer.writef32(V2.gn_buf, 8, 1.0)
    local ok, hit = try_call("MISC::GET_GROUND_Z_AND_NORMAL_FOR_3D_COORD", "v3,buf,buf->b", x, y, probe_z, V2.gz_buf, V2.gn_buf)
    if ok and hit == true then
        local gz = buffer.readf32(V2.gz_buf, 0)
        local nz = buffer.readf32(V2.gn_buf, 8)
        if is_finite(gz) and gz > -200.0 and gz < 3000.0 then
            return true, gz, if is_finite(nz) then nz else 1.0
        end
    end
    return false, 0.0, 1.0
end

V2.water_at = function(x: number, y: number, fallback_z: number): (boolean, number)
    if missing["WATER::GET_WATER_HEIGHT_NO_WAVES"] then
        return false, 0.0
    end
    local ok_hz, gz = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", x, y)
    local known = ok_hz and is_finite(gz) and gz > -200.0 and gz < 3000.0
    local probe_z = (if known then gz else fallback_z) + 40.0
    local st: any = state
    buffer.writef32(st.water_buf, 0, -9999.0)
    local ok_w, has_w = try_call("WATER::GET_WATER_HEIGHT_NO_WAVES", "v3,buf->b", x, y, probe_z, st.water_buf)
    if not ok_w or has_w ~= true then
        return false, 0.0
    end
    local water_z = buffer.readf32(st.water_buf, 0)
    if not is_finite(water_z) or water_z < -200.0 or water_z > 2000.0 then
        return false, 0.0
    end
    if known and gz > water_z + 0.5 then
        return false, 0.0
    end
    return true, water_z
end

V2.open_water = function(x: number, y: number, fallback_z: number): (boolean, number)
    local ok0, wz = V2.water_at(x, y, fallback_z)
    if not ok0 then
        return false, 0.0
    end
    local off = V2.WATER_OPEN_OFFSET
    if not V2.water_at(x + off, y, fallback_z)
        or not V2.water_at(x - off, y, fallback_z)
        or not V2.water_at(x, y + off, fallback_z)
        or not V2.water_at(x, y - off, fallback_z)
    then
        return false, 0.0
    end
    return true, wz
end

V2.water_near = function(x: number, y: number, fallback_z: number): (boolean, number, number, number)
    if missing["WATER::GET_WATER_HEIGHT_NO_WAVES"] then
        return false, x, y, fallback_z
    end
    local ok0, z0 = V2.open_water(x, y, fallback_z)
    if ok0 then
        return true, x, y, z0
    end
    local step = (math.pi * 2.0) / V2.WATER_DIRS
    for _, radius in ipairs(V2.WATER_RADII) do
        for i = 0, V2.WATER_DIRS - 1 do
            local ang = i * step
            local cx = x + radius * math.cos(ang)
            local cy = y + radius * math.sin(ang)
            local ok_c, cz = V2.open_water(cx, cy, fallback_z)
            if ok_c then
                return true, cx, cy, cz
            end
        end
    end
    return false, x, y, fallback_z
end

V2.stuck_reset = function(x: number, y: number, hdg_rad: number, began: boolean?)
    local sw = (state :: any).stuck
    sw.x = x
    sw.y = y
    sw.hdg = hdg_rad
    sw.last_s = now_ms / 1000.0
    sw.turned_s = -1e9
    sw.waited = 0.0
    sw.nowhere = 0.0
    sw.queued = 0.0
    sw.step = 0
    sw.known = true
    sw.began = if began == nil then true else began
end

-- Adapted from ADU stuck.h Watch::look (MIT): returns "nothing" | "again" | "backup" | "giveup".
V2.stuck_look = function(x: number, y: number, hdg_rad: number, speed: number, driver: string, calm: boolean, t: any): string
    local sw = (state :: any).stuck
    local now_s = now_ms / 1000.0
    if not sw.known then
        V2.stuck_reset(x, y, hdg_rad, true)
    end
    local dt_s = clamp(now_s - sw.last_s, 0.0, 2.0)
    sw.last_s = now_s
    local moved = math.sqrt((x - sw.x) * (x - sw.x) + (y - sw.y) * (y - sw.y))
    if moved > V2.STUCK_SOMEWHERE or (speed > V2.STUCK_MOVES and sw.step == 0) then
        V2.stuck_reset(x, y, hdg_rad, false)
        return "nothing"
    end
    if math.abs(V2.angle_diff(hdg_rad, sw.hdg)) > V2.STUCK_TURNS then
        sw.hdg = hdg_rad
        sw.turned_s = now_s
    end
    local waits = (driver == "waits")
    if calm and (waits or (driver == "idles" and sw.step > 0 and not sw.began)) and sw.waited < V2.STUCK_PATIENCE then
        sw.waited += dt_s
    else
        sw.nowhere += dt_s
        if waits and not calm then
            sw.queued += dt_s
        end
    end
    local over = if waits and not calm
        then (sw.nowhere - math.max(V2.STUCK_QUEUE, t.give_up))
        else (sw.nowhere - sw.queued - t.give_up)
    if over > 0.0 and (speed < V2.STUCK_STANDS or over > V2.STUCK_BACK_AND_FORTH) then
        return "giveup"
    end
    if speed >= V2.STUCK_STANDS or (now_s - sw.turned_s) < V2.STUCK_TURNS_FOR then
        return "nothing"
    end
    local due = if sw.step == 0 then (if sw.began then t.first else t.again)
        elseif sw.step == 1 then t.back_up
        elseif sw.step == 2 then t.back_up_again
        else math.huge
    if sw.step >= 3 or sw.nowhere < due then
        return "nothing"
    end
    local step_prev = sw.step
    sw.step += 1
    return if step_prev == 0 then "again" else "backup"
end

-- Smoothed, inside/outside-aware, backward-propagated bend speed profile (adapted from ADU v2.0.0 pilot.h, MIT).
-- Backwards compatible: if brake_override is nil, grip_override acts as the old grip_scale (0.65..1.0).
V2.bend_speed_limit = function(pts: any, kind: number, grip_override: number?, brake_override: number?): number
    if type(pts) ~= "table" or #pts < 4 then
        return math.huge
    end
    local n = #pts
    local xs: { number } = table.create(n)
    local ys: { number } = table.create(n)
    for i = 1, n do
        local p = pts[i]
        if type(p) ~= "table" then
            return math.huge
        end
        xs[i] = tonumber(p[1]) or 0.0
        ys[i] = tonumber(p[2]) or 0.0
    end
    -- Raw lateral offset of the car relative to GPS centerline (+ys = RIGHT, so +car_d = car is RIGHT of centerline;
    -- in this left-handed (fwd, +right) frame +s_bend = RIGHT turn, so 1 - s_bend * car_d < 1 on the inside lane).
    local car_d = clamp(-ys[1], -4.0, 4.0)
    -- 2-pass smoothing (endpoints pinned) removes small vertex jitter without flattening tight 90 deg city corners.
    for _ = 1, 2 do
        local prev_x, prev_y = xs[1], ys[1]
        for i = 2, n - 1 do
            local cx, cy = xs[i], ys[i]
            xs[i] = (prev_x + cx * 2.0 + xs[i + 1]) * 0.25
            ys[i] = (prev_y + cy * 2.0 + ys[i + 1]) * 0.25
            prev_x, prev_y = cx, cy
        end
    end
    local ds: { number } = table.create(n)
    ds[1] = 0.0
    local acc = 0.0
    for i = 2, n do
        local dx, dy = xs[i] - xs[i - 1], ys[i] - ys[i - 1]
        acc += math.sqrt(dx * dx + dy * dy)
        ds[i] = acc
    end
    if acc < 10.0 then
        return math.huge
    end
    local base_grip = if kind == 2 then V2.BEND_GRIP_BIKE else V2.BEND_GRIP_CAR
    local grip = if brake_override ~= nil
        then clamp(grip_override or base_grip, if kind == 2 then 4.5 else 5.5, if kind == 2 then 9.5 else 11.5)
        else base_grip * (if grip_override ~= nil then clamp(grip_override, 0.65, 1.0) else 1.0)
    local brake = if brake_override ~= nil then clamp(brake_override, 3.0, 8.0) else (0.7 * grip)
    local v_prof: { number } = table.create(n, 1e6)
    local end_i = n
    for i = 2, n - 1 do
        if ds[i] > 220.0 then
            end_i = i
            break
        end
        local worst_v = 1e6
        for _, reach in ipairs(V2.BEND_REACHES) do
            if i <= reach or i + reach > n then
                break
            end
            local inx, iny = xs[i] - xs[i - reach], ys[i] - ys[i - reach]
            local outx, outy = xs[i + reach] - xs[i], ys[i + reach] - ys[i]
            local lin = math.sqrt(inx * inx + iny * iny)
            local lout = math.sqrt(outx * outx + outy * outy)
            if lin >= 2.0 and lout >= 2.0 then
                local cross = inx * outy - iny * outx
                local dot = inx * outx + iny * outy
                -- Exact half-window arc length handles non-uniform vertex spacing (dense in bends, sparse on straights).
                local metres = math.max((ds[i + reach] - ds[i - reach]) * 0.5, 2.5)
                local raw_ang = math.atan2(cross, dot)
                local abs_ang = math.abs(raw_ang)
                local min_ang = if reach == 1 then 0.22 elseif reach == 2 then 0.10 else 0.05
                if abs_ang > min_ang then
                    local curv = abs_ang / metres
                    if curv > 0.004 then
                        local curv_eff = 1.0 / ((1.0 / curv) + V2.BEND_CUTS)
                        local s_bend = if raw_ang >= 0.0 then curv_eff else -curv_eff
                        -- Inside lane of a bend has a tighter radius than the centerline; outside lane is wider.
                        local inside = clamp(1.0 - s_bend * car_d, 0.55, 1.25)
                        local v_bend = math.sqrt((grip * inside) / curv_eff)
                        if v_bend < worst_v then
                            worst_v = v_bend
                        end
                    end
                end
            end
        end
        v_prof[i] = worst_v
    end
    -- Backward propagation along the smoothed GPS line so braking begins smoothly far ahead of long curves.
    for i = end_i, 2, -1 do
        local step = math.max(ds[i] - ds[i - 1], 0.0)
        local vn = v_prof[i]
        if vn < 1e5 then
            local allow = math.sqrt(vn * vn + 2.0 * brake * step)
            if allow < v_prof[i - 1] then
                v_prof[i - 1] = allow
            end
        end
    end
    return if v_prof[1] < 1e5 then v_prof[1] else math.huge
end

-- Acceleration curve vs speed (m/s2 at full gas, every 5 m/s; adapted from ADU v2.0.0 pilot.h, MIT).
V2.GAS_GIVES = { 5.5, 5.5, 5.8, 5.3, 4.7, 3.4, 2.8, 2.0, 1.6, 0.8, 0.5, 0.2 }
V2.gas_gives = function(v: number): number
    local x = clamp(v / 5.0, 0.0, 10.99)
    local i = math.floor(x) + 1
    local t = x - math.floor(x)
    local a = V2.GAS_GIVES[i] or 0.2
    local b = V2.GAS_GIVES[i + 1] or a
    return a + (b - a) * t
end

V2.car_load_profiles = function()
    if V2.car_profiles_loaded then
        return
    end
    V2.car_profiles_loaded = true
    local raw = vise.storage.get("car_profiles")
    if type(raw) ~= "string" or #raw == 0 then
        return
    end
    for entry in string.gmatch(raw, "[^;]+") do
        local key, hs, bs, ps, ts = string.match(entry, "^([^:]+):([%d%.]+)/([%d%.]+)/([%d%.]+)/([%d%.]+)$")
        local h, b, p, top = tonumber(hs), tonumber(bs), tonumber(ps), tonumber(ts)
        if key ~= nil and h ~= nil and b ~= nil and p ~= nil and top ~= nil then
            V2.car_profiles[key] = {
                holds = clamp(h, 6.0, 18.0),
                brakes = clamp(b, 6.5, 18.0),
                pulls = clamp(p, 0.15, 3.2),
                top = clamp(top, 22.0, 100.0),
                seen = 1,
            }
        end
    end
end

V2.car_save_profiles = function(force: boolean?)
    if not V2.car_profiles_dirty then
        return
    end
    if not force and (now_ms - V2.car_profiles_saved_ms) < V2.CAR_SAVE_EVERY_MS then
        return
    end
    local list: { { key: string, p: any } } = {}
    for k, p in pairs(V2.car_profiles) do
        table.insert(list, { key = k, p = p })
    end
    table.sort(list, function(a, b)
        return (tonumber(a.p.seen) or 0) > (tonumber(b.p.seen) or 0)
    end)
    local parts: { string } = {}
    local lim = math.min(#list, V2.CAR_PROFILES_MAX)
    for i = 1, lim do
        local p = list[i].p
        parts[i] = string.format("%s:%.2f/%.2f/%.2f/%.1f", list[i].key, p.holds, p.brakes, p.pulls, p.top)
    end
    vise.storage.set("car_profiles", table.concat(parts, ";"))
    V2.car_profiles_dirty = false
    V2.car_profiles_saved_ms = now_ms
end

V2.car_get_profile = function(veh: string, kind: number, heavy_t: number): any
    V2.car_load_profiles()
    local key = V2.car_active_key
    if key == nil then
        local ok_m, model_u64 = try_call("ENTITY::GET_ENTITY_MODEL", "h->u64", veh)
        if ok_m and type(model_u64) == "string" and #model_u64 > 2 then
            key = model_u64
            V2.car_active_key = key
        else
            key = if kind == 2 then "default_bike" else "default_car"
        end
    end
    local prof = V2.car_profiles[key]
    local most = if kind == 2 then 11.5 else (16.5 - 6.0 * clamp(heavy_t, 0.0, 1.0))
    if prof == nil then
        local top = if kind == 2 then 58.0 else 56.0
        local ok_top, est_top = try_call("VEHICLE::GET_VEHICLE_ESTIMATED_MAX_SPEED", "h->f32", veh)
        if ok_top and is_finite(est_top) and est_top >= 20.0 and est_top <= 110.0 then
            top = clamp(est_top, 22.0, 100.0)
        end
        local pulls = clamp(1.15 * ((top / 56.0) ^ 1.4), 0.35, 2.2)
        local brakes = clamp(9.0 + 0.14 * (top - 50.0), 9.0, 12.5)
        local base_h = clamp(13.0 + 0.20 * (top - 56.0), 13.0, 18.0)
        if kind == 2 then
            base_h = base_h * 0.75
        end
        prof = {
            holds = math.min(base_h, 0.9 * most),
            brakes = brakes,
            pulls = pulls,
            top = top,
            seen = now_ms,
        }
        V2.car_profiles[key] = prof
        if cfg.debug_log then
            vise.log(string.format("fsd: car profile init %s top=%.0fkm/h holds=%.1f brakes=%.1f pulls=%.2f", key, top * 3.6, prof.holds, prof.brakes, prof.pulls))
        end
    else
        prof.seen = now_ms
        if prof.holds > most then
            prof.holds = most
        end
    end
    return prof, most
end

V2.car_reset_feel = function()
    local f = V2.car_feel
    f.was_v = -1.0
    f.gained = 0.0
    f.shock = 0.0
    f.brake_held = 0.0
    f.accel_held = 0.0
    f.wide_held = 0.0
    f.prev_fx = nil
    f.prev_fy = nil
    f.turn_rate = 0.0
    V2.car_active_key = nil
    V2.car_last_brake_cmd = 0.0
end

-- Real-time per-model learning (adapted from ADU v2.0.0 pilot.h Feel::watch, MIT).
-- Learns grip (holds), real braking (brakes), and acceleration (pulls) from manual, AI, or FSD driving.
V2.car_learn_tick = function(veh: string, dt: number, kind: number, heavy_t: number?)
    if (kind ~= 1 and kind ~= 2) or dt < 0.004 or dt > 0.1 then
        return
    end
    local f = V2.car_feel
    local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
    if not ok_s or not is_finite(spd) or spd < 0.0 then
        return
    end
    local prof, most = V2.car_get_profile(veh, kind, heavy_t or 0.0)
    local raw_gain = if f.was_v >= 0.0 then (spd - f.was_v) / dt else 0.0
    f.was_v = spd
    local ok_col, hit = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
    if math.abs(raw_gain) > 19.0 or (ok_col and hit == true) then
        f.shock = 0.6
    else
        f.shock = math.max(f.shock - dt, 0.0)
    end
    f.gained += (clamp(raw_gain, -19.0, 19.0) - f.gained) * math.min(1.0, dt / 0.12)
    local ok_aw, on_ground = try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
    local odd = (f.shock > 0.0) or (not ok_aw) or (on_ground ~= true)
    local slides = 0.0
    local ok_fv, fvx, fvy, _fvz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    if ok_fv and is_finite(fvx) and is_finite(fvy) then
        local flen = math.sqrt(fvx * fvx + fvy * fvy)
        if flen > 0.001 then
            local nx, ny = fvx / flen, fvy / flen
            if f.prev_fx ~= nil and f.prev_fy ~= nil then
                local dot_f = clamp(nx * f.prev_fx + ny * f.prev_fy, -1.0, 1.0)
                f.turn_rate = math.acos(dot_f) / dt
            end
            f.prev_fx, f.prev_fy = nx, ny
            if spd > 5.0 then
                local ok_v, vx, vy, _vz = try_call("ENTITY::GET_ENTITY_VELOCITY", "h->v3", veh)
                if ok_v and is_finite(vx) and is_finite(vy) then
                    local vl = math.sqrt(vx * vx + vy * vy)
                    if vl > 3.0 then
                        slides = math.abs(math.atan2(nx * vy - ny * vx, nx * vx + ny * vy))
                    end
                end
            end
        end
    end
    if odd then
        f.brake_held = 0.0
        f.accel_held = 0.0
        f.wide_held = 0.0
        return
    end
    local lat_a = math.abs(f.turn_rate * spd)
    local changed = false
    -- Lateral grip learning (holds): never climb upward while anti-drift force is artificially suppressing slip.
    local ad_aided = (now_ms - (V2.antidrift_at_ms or -10000.0)) < 250.0
    if spd > 8.0 then
        if not ad_aided and lat_a > prof.holds and slides < 0.20 then
            local nh = math.min(prof.holds + 4.0 * dt, most)
            if math.abs(nh - prof.holds) > 0.001 then prof.holds = nh; changed = true end
            f.wide_held = 0.0
        elseif not ad_aided and lat_a > 0.60 * prof.holds and slides < 0.035 then
            local nh = math.min(prof.holds + 0.5 * dt, most)
            if math.abs(nh - prof.holds) > 0.001 then prof.holds = nh; changed = true end
            f.wide_held = 0.0
        elseif lat_a > 0.80 * prof.holds and slides > 0.16 then
            f.wide_held += dt
            if f.wide_held > 0.35 then
                local target_h = math.max(lat_a / 0.90, 6.0)
                if target_h < prof.holds then
                    prof.holds += (target_h - prof.holds) * math.min(1.0, 0.5 * dt)
                    changed = true
                end
            end
        else
            f.wide_held = 0.0
        end
    else
        f.wide_held = 0.0
    end
    -- Straight-line braking & acceleration learning.
    local low_turn = lat_a < 0.40 * prof.holds
    if spd > 5.0 and low_turn then
        local hard_cmd = V2.car_last_brake_cmd >= 7.5
        if (hard_cmd or f.gained < -prof.brakes) and f.gained < -3.0 then
            f.brake_held += dt
            f.accel_held = 0.0
            if f.brake_held >= 0.40 then
                local meas = -(f.gained + 0.6)
                if meas > prof.brakes then
                    local nb = clamp(prof.brakes + (meas - prof.brakes) * math.min(1.0, 1.0 * dt), 6.5, 18.0)
                    if math.abs(nb - prof.brakes) > 0.002 then prof.brakes = nb; changed = true end
                elseif hard_cmd and meas > 5.0 then
                    local nb = clamp(prof.brakes + (meas - prof.brakes) * math.min(1.0, 0.45 * dt), 6.5, 18.0)
                    if math.abs(nb - prof.brakes) > 0.002 then prof.brakes = nb; changed = true end
                end
            end
        elseif f.gained > 1.2 and spd < 40.0 then
            f.accel_held += dt
            f.brake_held = 0.0
            if f.accel_held >= 0.40 then
                local est_p = (f.gained + 0.6) / math.max(V2.gas_gives(spd), 0.25)
                local np = clamp(prof.pulls + (est_p - prof.pulls) * math.min(1.0, 0.8 * dt), 0.15, 3.2)
                if math.abs(np - prof.pulls) > 0.001 then prof.pulls = np; changed = true end
            end
        else
            f.brake_held = 0.0
            f.accel_held = 0.0
        end
    else
        f.brake_held = 0.0
        f.accel_held = 0.0
    end
    if changed then
        V2.car_profiles_dirty = true
    end
    V2.car_save_profiles(false)
end

-- Automatic GPS-based turn signals for Cruise / Fast / Race ONLY (Street uses the game's own).
local ap_blinker = 0 -- 0 = off, 1 = left, -1 = right (tracks only blinkers set by this script)
local ap_blinker_at = 0.0 -- throttled check timestamp (ms)
local ap_blinker_hold_until = 0.0 -- minimum hold time (ms) to avoid flicker
local ap_gps_slot = -1 -- active GPS route slot for current destination (-1 if unknown)
local gps_idx_buf = buffer.create(4)
local gps_vec_buf = buffer.create(16)

local function in_world_bounds(x: number, y: number, z: number): boolean
    return is_finite(x) and is_finite(y) and is_finite(z)
        and (x ~= 0.0 or y ~= 0.0)
        and math.abs(x) < 1e5 and math.abs(y) < 1e5 and math.abs(z) < 1e4
end

local function gps_event_fresh(): boolean
    local st: any = state
    return st.gps ~= nil and (now_ms - st.gps_at_ms) <= 1200.0
end

local function gps_event_active(): boolean
    local st: any = state
    return gps_event_fresh() and st.gps.active == true
end

local function read_gps_slot_point(slot: number, idx: number): (boolean, number, number, number)
    if slot ~= 0 and slot ~= 1 then
        return false, 0.0, 0.0, 0.0
    end
    buffer.writei32(gps_idx_buf, 0, idx)
    local ok_pt, got = try_call("PATH::_GET_POINT_OF_ROUTE_IN_GPS_SLOT", "i32,buf,buf->b", slot, gps_idx_buf, gps_vec_buf)
    if not ok_pt or got ~= true then
        return false, 0.0, 0.0, 0.0
    end
    local x = buffer.readf32(gps_vec_buf, 0)
    local y = buffer.readf32(gps_vec_buf, 4)
    local z = buffer.readf32(gps_vec_buf, 8)
    if in_world_bounds(x, y, z) then
        return true, x, y, z
    end
    return false, 0.0, 0.0, 0.0
end

-- Helper: wrong-way penalty (+25 m) when projecting onto a self-crossing/loop route (ADU gps_line.h, MIT).
-- Defined AFTER read_gps_slot_point so Luau captures the local upvalue instead of resolving a nil global.
V2.route_wrong_way_pen = function(slot: number, idx: number, raw_count: number, fx: number, fy: number): number
    local i0 = math.max(0, idx - 1)
    local i1 = math.min(raw_count - 1, idx + 1)
    if i1 <= i0 then
        return 0.0
    end
    local ok0, x0, y0 = read_gps_slot_point(slot, i0)
    local ok1, x1, y1 = read_gps_slot_point(slot, i1)
    if not ok0 or not ok1 then
        return 0.0
    end
    local wx, wy = x1 - x0, y1 - y0
    local wl = math.sqrt(wx * wx + wy * wy)
    if wl < 0.1 then
        return 0.0
    end
    if (fx * wx + fy * wy) <= 0.35 * wl then
        return 25.0 * 25.0
    end
    return 0.0
end

-- Shared native GPS slot finder + nearest-vertex search + route walk direction (replaces 4 duplicated loops).
V2.gps_find_nearest = function(px: number, py: number, min_pts: number, fw_x: number?, fw_y: number?): (number, number, number, number, number)
    local slot_found, raw_count = -1, 0
    local function try_slot(slot: number): boolean
        local ok_h, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
        if ok_h and has == true then
            local ok_c, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
            if ok_c and is_finite(cnt) and cnt > min_pts then
                slot_found = slot
                raw_count = math.min(math.floor(cnt), 2559)
                return true
            end
        end
        return false
    end
    if (ap_gps_slot == 0 or ap_gps_slot == 1) then try_slot(ap_gps_slot) end
    if slot_found < 0 then
        for slot = 0, 1 do
            if try_slot(slot) then break end
        end
    end
    if slot_found < 0 or raw_count <= min_pts then return -1, 0, 0, 1, 0 end
    local has_fw = fw_x ~= nil and fw_y ~= nil and (fw_x * fw_x + fw_y * fw_y) > 0.01
    local coarse = if raw_count > 120 then 8 elseif raw_count > 60 then 4 else 1
    local approx_i, best_d2 = 0, math.huge
    for i = 0, raw_count - 1, coarse do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if has_fw then d2 += V2.route_wrong_way_pen(slot_found, i, raw_count, fw_x :: number, fw_y :: number) end
            if d2 < best_d2 then best_d2 = d2; approx_i = i end
        end
    end
    local i_near = approx_i
    for i = math.max(0, approx_i - coarse - 2), math.min(raw_count - 1, approx_i + coarse + 2) do
        local ok_pt, rx, ry = read_gps_slot_point(slot_found, i)
        if ok_pt then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if has_fw then d2 += V2.route_wrong_way_pen(slot_found, i, raw_count, fw_x :: number, fw_y :: number) end
            if d2 < best_d2 then best_d2 = d2; i_near = i end
        end
    end
    local step, limit_idx = 1, raw_count - 1
    if ap_wp_x ~= nil and ap_wp_y ~= nil then
        local ok0, x0, y0 = read_gps_slot_point(slot_found, 0)
        local okN, xN, yN = read_gps_slot_point(slot_found, raw_count - 1)
        if ok0 and okN then
            local d0 = (x0 - ap_wp_x) * (x0 - ap_wp_x) + (y0 - ap_wp_y) * (y0 - ap_wp_y)
            local dN = (xN - ap_wp_x) * (xN - ap_wp_x) + (yN - ap_wp_y) * (yN - ap_wp_y)
            if d0 < dN then step = -1; limit_idx = 0 end
        end
    end
    return slot_found, raw_count, i_near, step, limit_idx
end

V2.esc_reset = function()
    local e = V2.esc
    e.phase = "idle"
    e.still_ms = 0.0
    e.started_ms = 0.0
    e.wait_started_ms = 0.0
    e.wait_check_at_ms = 0.0
    e.cd_until_ms = 0.0
    e.dir = 0
    e.is_oncoming = false
    e.resume_boost_until_ms = 0.0
    e.resume_boost_onc = false
    e.paused_abort = false
    e.tries = 0
    e.log_at_ms = 0.0
end

local function has_any_gps_route(): boolean
    if gps_event_active() then
        return true
    end
    for slot = 0, 1 do
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
            if ok_cnt and is_finite(cnt) and cnt > 1 then
                return true
            end
        end
    end
    return false
end

local function get_destination_coords(veh: string?): (boolean, number, number, number, number, string)
    local st: any = state
    local g = if gps_event_active() then st.gps else nil
    local has_car = false
    local cx, cy = 0.0, 0.0
    if veh ~= nil then
        local ok_c, px, py = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        if ok_c and is_finite(px) and is_finite(py) then
            has_car = true
            cx, cy = px, py
        end
    end

    -- Priority 1: manual waypoint set by the player on the map.
    local ok_wp, wp_active = try_call("MAP::IS_WAYPOINT_ACTIVE", "->b")
    if ok_wp and wp_active == true then
        local ok_wc, wx, wy, wz = try_call("MAP::_GET_WAYPOINT_COORDS", "->v3")
        if ok_wc and in_world_bounds(wx, wy, wz) then
            local matched_slot = -1
            if g ~= nil and (tonumber(g.slot) == 0 or tonumber(g.slot) == 1) then
                local gdx, gdy = tonumber(g.dx) or 0.0, tonumber(g.dy) or 0.0
                if in_world_bounds(gdx, gdy, tonumber(g.dz) or 0.0) then
                    local gd2 = (gdx - wx) * (gdx - wx) + (gdy - wy) * (gdy - wy)
                    if gd2 <= 250.0 * 250.0 then
                        matched_slot = math.floor(tonumber(g.slot) :: number)
                    end
                end
            end
            if matched_slot < 0 and not (gps_event_fresh() and st.gps.pending == true) then
                local best_d2 = 250.0 * 250.0
                for slot = 0, 1 do
                    local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
                    if ok_has and has == true then
                        local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                        if ok_cnt and is_finite(cnt) and cnt > 1 then
                            local last_idx = math.min(math.floor(cnt), 2559) - 1
                            local ok0, x0, y0 = read_gps_slot_point(slot, 0)
                            if ok0 then
                                local d2 = (x0 - wx) * (x0 - wx) + (y0 - wy) * (y0 - wy)
                                if d2 < best_d2 then best_d2 = d2; matched_slot = slot end
                            end
                            local okN, xN, yN = read_gps_slot_point(slot, last_idx)
                            if okN then
                                local d2 = (xN - wx) * (xN - wx) + (yN - wy) * (yN - wy)
                                if d2 < best_d2 then best_d2 = d2; matched_slot = slot end
                            end
                        end
                    end
                end
            end
            return true, wx, wy, wz, matched_slot, "waypoint"
        end
    end

    -- Priority 2: active direct GPS route from fsd:gps (Slots 0/1 only, race skipped by C++).
    if g ~= nil then
        local gdx, gdy, gdz = tonumber(g.dx) or 0.0, tonumber(g.dy) or 0.0, tonumber(g.dz) or 0.0
        local gslot = math.floor(tonumber(g.slot) or -1)
        if (gslot == 0 or gslot == 1) and in_world_bounds(gdx, gdy, gdz) then
            return true, gdx, gdy, gdz, gslot, "gps_slot_" .. tostring(gslot)
        end
    end

    -- Priority 3: native fallback strictly restricted to Slots 0 and 1.
    if gps_event_fresh() and st.gps.pending == true then
        return false, 0.0, 0.0, 0.0, -1, "pending"
    end
    for slot = 0, 1 do
        local ok_has, has = try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
        if ok_has and has == true then
            local ok_cnt, cnt = try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
            if ok_cnt and is_finite(cnt) and cnt > 1 then
                local last_idx = math.min(math.floor(cnt), 2559) - 1
                local ok0, x0, y0, z0 = read_gps_slot_point(slot, 0)
                local okN, xN, yN, zN = read_gps_slot_point(slot, last_idx)
                if ok0 and okN and has_car then
                    local d0 = (x0 - cx) * (x0 - cx) + (y0 - cy) * (y0 - cy)
                    local dN = (xN - cx) * (xN - cx) + (yN - cy) * (yN - cy)
                    -- For Slot 1 (mission), require the nearer endpoint to be within 150 m of car.
                    if slot == 1 and math.min(d0, dN) > 150.0 * 150.0 then
                        continue
                    end
                    if d0 > dN then
                        return true, x0, y0, z0, slot, "gps_slot_" .. tostring(slot)
                    else
                        return true, xN, yN, zN, slot, "gps_slot_" .. tostring(slot)
                    end
                elseif okN and slot == 0 then
                    return true, xN, yN, zN, slot, "gps_slot_0"
                elseif ok0 and slot == 0 then
                    return true, x0, y0, z0, slot, "gps_slot_0"
                end
            end
        end
    end

    return false, 0.0, 0.0, 0.0, -1, "none"
end

-- Road snapping using exact ground-Z probe (never roof-height GET_APPROX_HEIGHT_FOR_POINT near buildings).
local function snap_to_road(wx: number, wy: number, wz: number, car_z: number): (number, number, number)
    local probe_z = if math.abs(wz) > 0.05 then wz else car_z
    local ok_on, on_road = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", wx, wy, probe_z)
    if ok_on and on_road == true then
        return wx, wy, probe_z
    end
    local step_angle = (math.pi * 2.0) / ROAD_SEARCH_DIRS
    for _, radius in ipairs(ROAD_SEARCH_RADII) do
        for i = 0, ROAD_SEARCH_DIRS - 1 do
            local angle = i * step_angle
            local cx = wx + math.cos(angle) * radius
            local cy = wy + math.sin(angle) * radius
            local ok_g, gz = V2.probe_ground_z(cx, cy, probe_z + 2.5)
            local cz = if ok_g then (gz + 0.1) else probe_z
            local ok_rd, is_rd = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", cx, cy, cz)
            if ok_rd and is_rd == true then
                return cx, cy, cz + 0.4
            end
        end
    end
    local ok_nav, nx, ny, nz = try_call("PATH::_FIND_CLOSEST_NAVMESH_POINT", "v3,f32,i32->v3", wx, wy, probe_z, 120.0, 0)
    if ok_nav and is_finite(nx) and is_finite(ny) and is_finite(nz) and (math.abs(nx) > 0.01 or math.abs(ny) > 0.01) then
        return nx, ny, nz + 0.5
    end
    return wx, wy, probe_z
end

local function flat_dist(ax: number, ay: number, bx: number, by: number): number
    local dx = ax - bx
    local dy = ay - by
    return math.sqrt(dx * dx + dy * dy)
end

-- Smart overtaking powered by fsd-radar.asi (safe C++ vehicle pool radar).
local ap_radar: { [string]: any }? = nil
local ap_radar_at_ms = -10000.0
local ap_overtake_dir = 0 -- 0 = normal, 1 = passing left, -1 = passing right
local ap_overtake_started_ms = 0.0
local ap_overtake_style_applied = false
local ap_overtake_took_task = false

if vise.events ~= nil and type(vise.events.on) == "function" then
    vise.events.on("fsd:radar", function(payload: any)
        if type(payload) == "table" and payload.ok == true then
            ap_radar = payload
            ap_radar_at_ms = now_ms
            if (tonumber(payload.lod) or 999.0) < 105.0 and (tonumber(payload.los) or 0.0) > 1.5 then
                rt.ap_last_oncoming_left_ms = now_ms
            end
            if (tonumber(payload.rod) or 999.0) < 105.0 and (tonumber(payload.ros) or 0.0) > 1.5 then
                rt.ap_last_oncoming_right_ms = now_ms
            end
            -- Latch NPC turn signals for 1.5 s so the dark half of each blink doesn't wipe them out.
            local ab = tonumber(payload.ab) or 0.0
            if ab ~= 0.0 then
                rt.ap_ab_val = ab
                rt.ap_ab_until_ms = now_ms + 1500.0
            elseif (tonumber(payload.ad) or 999.0) > 100.0 then
                rt.ap_ab_until_ms = 0.0
            end
            local lb = tonumber(payload.lb) or 0.0
            if lb ~= 0.0 then
                rt.ap_lb_val = lb
                rt.ap_lb_until_ms = now_ms + 1500.0
            elseif (tonumber(payload.lsb) or 0.0) < 0.5 then
                rt.ap_lb_until_ms = 0.0
            end
            local rb = tonumber(payload.rb) or 0.0
            if rb ~= 0.0 then
                rt.ap_rb_val = rb
                rt.ap_rb_until_ms = now_ms + 1500.0
            elseif (tonumber(payload.rsb) or 0.0) < 0.5 then
                rt.ap_rb_until_ms = 0.0
            end
        end
    end)
    vise.events.on("fsd:gps", function(payload: any)
        if type(payload) == "table" and payload.ok == true then
            local st: any = state
            st.gps = payload
            st.gps_at_ms = now_ms
        end
    end)
    vise.events.on("fsd:roads", function(payload: any)
        if type(payload) == "table" and payload.ok == true then
            local st: any = state
            st.road_lanes = tonumber(payload.lanes) or 2
            st.road_ego_lat = tonumber(payload.ego_lat) or 0.0
            st.road_lat_ok = payload.lat_ok == true
            st.roads_at_ms = now_ms
        end
    end)
end

local function radar_fresh(): boolean
    return ap_radar ~= nil and (now_ms - ap_radar_at_ms) <= 1500.0
end

local function rnum(key: string, fallback: number): number
    if ap_radar == nil then
        return fallback
    end
    local v = tonumber(ap_radar[key])
    return if is_finite(v) then v else fallback
end

local function rgap(gap_key: string, dist_key: string, fallback_pad: number): number
    if ap_radar == nil then
        return 999.0
    end
    local g = tonumber(ap_radar[gap_key])
    if is_finite(g) then
        return g
    end
    local d = tonumber(ap_radar[dist_key])
    if is_finite(d) then
        return if d >= 900.0 then d else math.max(0.0, d - fallback_pad)
    end
    return 999.0
end

local function radar_car_ahead(max_dist: number): boolean
    return radar_fresh() and rgap("ag", "ad", 4.8) < max_dist
end

local function radar_car_behind(max_dist: number): boolean
    return radar_fresh() and rgap("bg", "bd", 4.8) < max_dist
end

local ap_steer_bias_active = false

local function set_steer_bias(veh: string?, bias: number)
    if veh == nil then
        ap_steer_bias_active = false
        return
    end
    if bias == 0.0 and not ap_steer_bias_active then
        return
    end
    try_call("VEHICLE::SET_VEHICLE_STEER_BIAS", "h,f32->", veh, bias)
    ap_steer_bias_active = (bias ~= 0.0)
end

local function get_gps_point_ahead(veh: string, look_m: number): (boolean, number, number, number)
    local st: any = state
    -- Prefer direct C++ GPS lookahead point (~480 m along oriented route, up to 2559 pts).
    if gps_event_active() and type(st.gps.ahead) == "table" and look_m >= 200.0 then
        local ax = tonumber(st.gps.ahead.x) or 0.0
        local ay = tonumber(st.gps.ahead.y) or 0.0
        local az = tonumber(st.gps.ahead.z) or 0.0
        local adist = tonumber(st.gps.ahead.dist_m) or 0.0
        if adist >= 40.0 and in_world_bounds(ax, ay, az) then
            return true, ax, ay, az
        end
    end
    local ok_pos, px, py, pz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    if not ok_pos or not is_finite(px) or not is_finite(py) or not is_finite(pz) then
        return false, 0.0, 0.0, 0.0
    end
    local slot_found, raw_count, i_near, step, limit_idx = V2.gps_find_nearest(px, py, 2, nil, nil)
    if slot_found >= 0 and raw_count > 2 then
        local acc = 0.0
        local ok_prev, prev_x, prev_y, prev_z = read_gps_slot_point(slot_found, i_near)
        if ok_prev then
            local cur = i_near
            local tx, ty, tz = prev_x, prev_y, prev_z
            while (step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx) do
                local nxt = cur + step
                local ok_n, nx, ny, nz = read_gps_slot_point(slot_found, nxt)
                if ok_n then
                    acc += flat_dist(prev_x, prev_y, nx, ny)
                    prev_x, prev_y, prev_z = nx, ny, nz
                    tx, ty, tz = nx, ny, nz
                    if acc >= look_m then return true, tx, ty, tz end
                end
                cur = nxt
            end
            if acc >= 40.0 then return true, tx, ty, tz end
        end
    end
    return false, 0.0, 0.0, 0.0
end

-- Detects real upcoming turns or sharp bends (local ±15 m window) along the active GPS route.
-- Prefers direct fsd:gps native turn instructions + local sharp-bend detector (immune to gentle highway sweeps).
-- Returns: (dir: 1=left, -1=right, 0=none, angle_deg, dist_m).
local function get_upcoming_gps_turn(veh: string, speed: number, min_angle_deg: number): (number, number, number)
    local st: any = state
    local look_m = clamp(60.0 + speed * 3.8, 65.0, 220.0)
    local function turn_allow_v(ang_deg: number, dist_m: number): number
        local ct = clamp(28.0 - (ang_deg - 15.0) * 0.48, 10.5, 24.0)
        return math.sqrt(ct * ct + 2.0 * 5.0 * math.max(dist_m - 16.0, 0.0))
    end
    if gps_event_active() then
        local best_dir, best_ang, best_dist = 0, 0.0, 999.0
        local best_v = math.huge
        local t = st.gps.turn
        if type(t) == "table" then
            local code = math.floor(tonumber(t.code) or 0)
            local side = math.floor(tonumber(t.side) or 0)
            local td = tonumber(t.dist_m) or 999.0
            local ta = tonumber(t.ang) or 0.0
            if (code == 2 or code == 4 or code == 5 or code == 6) and (side == 1 or side == 2) and td <= look_m then
                if ta <= 0.0 then ta = if code == 6 then 160.0 elseif code == 2 then 80.0 else 45.0 end
                if ta >= min_angle_deg then
                    best_dir = if side == 2 then 1 else -1
                    best_ang = ta
                    best_dist = td
                    best_v = turn_allow_v(ta, td)
                end
            end
        end
        local sh = st.gps.sharp
        if type(sh) == "table" then
            local sd = tonumber(sh.dist_m) or 999.0
            local sa = tonumber(sh.ang) or 0.0
            local sdir = math.floor(tonumber(sh.dir) or 0)
            if (sdir == 1 or sdir == -1) and sd <= look_m and sa >= math.max(min_angle_deg, 30.0) then
                local sv = turn_allow_v(sa, sd)
                if sv < best_v then
                    best_dir = sdir
                    best_ang = sa
                    best_dist = sd
                    best_v = sv
                end
            end
        end
        rt.ap_exit_dir, rt.ap_exit_angle, rt.ap_exit_dist = best_dir, best_ang, best_dist
        return best_dir, best_ang, best_dist
    end

    if now_ms < rt.ap_exit_check_at_ms then
        return rt.ap_exit_dir, rt.ap_exit_angle, rt.ap_exit_dist
    end
    rt.ap_exit_check_at_ms = now_ms + 150.0
    rt.ap_exit_dir, rt.ap_exit_angle, rt.ap_exit_dist = 0, 0.0, 999.0

    local ok_pos, px, py = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    if not ok_pos or not is_finite(px) or not is_finite(py) then
        return 0, 0.0, 999.0
    end
    local ok_fw, fw_x, fw_y = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    local slot_found, raw_count, i_near, step, limit_idx = V2.gps_find_nearest(
        px, py, 3,
        if ok_fw and is_finite(fw_x) then fw_x else nil,
        if ok_fw and is_finite(fw_y) then fw_y else nil
    )
    if slot_found < 0 or raw_count <= 3 then
        return 0, 0.0, 999.0
    end

    local route: { { x: number, y: number, d: number } } = {}
    local ok_p0, p0x, p0y = read_gps_slot_point(slot_found, i_near)
    if not ok_p0 then
        return 0, 0.0, 999.0
    end
    table.insert(route, { x = p0x, y = p0y, d = 0.0 })
    local acc = 0.0
    local cur = i_near
    local prev_x, prev_y = p0x, p0y
    while ((step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx)) and #route < 90 do
        cur += step
        local ok_n, nx, ny = read_gps_slot_point(slot_found, cur)
        if ok_n then
            local seg = flat_dist(prev_x, prev_y, nx, ny)
            if seg >= 1.0 then
                acc += seg
                prev_x, prev_y = nx, ny
                table.insert(route, { x = nx, y = ny, d = acc })
                if acc >= look_m + 15.0 then
                    break
                end
            end
        end
    end
    if #route < 3 or acc < 24.0 then
        return 0, 0.0, 999.0
    end

    -- Local turn window (s-15 m .. s vs s .. s+15 m); pick the turn requiring lowest v_allow (most urgent).
    local need_ang = math.max(min_angle_deg, 30.0)
    local best_v = math.huge
    for i = 2, #route - 1 do
        local ds = route[i].d
        if ds >= 10.0 and ds <= look_m then
            local ib = i
            while ib > 1 and (ds - route[ib].d) < 15.0 do
                ib -= 1
            end
            local jf = i
            while jf < #route and (route[jf].d - ds) < 15.0 do
                jf += 1
            end
            local bx, by = route[i].x - route[ib].x, route[i].y - route[ib].y
            local fx, fy = route[jf].x - route[i].x, route[jf].y - route[i].y
            local blen = math.sqrt(bx * bx + by * by)
            local flen = math.sqrt(fx * fx + fy * fy)
            if blen >= 6.0 and flen >= 6.0 then
                local bux, buy = bx / blen, by / blen
                local fux, fuy = fx / flen, fy / flen
                local cross = bux * fuy - buy * fux
                local dot = bux * fux + buy * fuy
                local angle_deg = math.deg(math.atan2(math.abs(cross), dot))
                if angle_deg >= need_ang then
                    local tv = turn_allow_v(angle_deg, ds)
                    if tv < best_v then
                        best_v = tv
                        rt.ap_exit_dir = if cross > 0.0 then 1 else -1
                        rt.ap_exit_angle = angle_deg
                        rt.ap_exit_dist = ds
                    end
                end
            end
        end
    end
    return rt.ap_exit_dir, rt.ap_exit_angle, rt.ap_exit_dist
end

local function issue_autopilot_to_coord(veh: string, dx: number, dy: number, dz: number, pace: number, style_num: number, no_limit: boolean): boolean
    local full_style = bit32.bor(style_num, K_GPS_ROUTE)
    local style_u64 = string.format("0x%016X", full_style)
    try_call("VEHICLE::_ALLOW_AUTOPILOT_FOR_VEHICLE", "h,b->", veh, true)
    local ok_ap = try_call(
        "TASK::_TASK_VEHICLE_AUTOPILOT_TO_COORD",
        "h,i32,v3,f32,u64->",
        veh,
        AUTOPILOT_MISSION,
        dx,
        dy,
        dz,
        pace,
        style_u64
    )
    try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, true)
    try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, no_limit)
    return ok_ap
end

local function apply_overtake_style(me: string, veh: string, overtaking: boolean)
    if not ap_using_gps or state.kind >= 3 then
        ap_overtake_style_applied = overtaking
        return
    end
    local base_style = ap_base_gps_style(ap_speed_mode)
    local pace = ap_live_pace(veh, ap_speed_mode)
    local no_limit = AP_MODE_NO_LIMIT[ap_speed_mode]

    if overtaking then
        -- Aim ~480 m forward along our OWN GPS line so free autopilot NEVER tries to U-turn
        -- AND never reaches the temporary point and brakes to 0 in the middle of the road.
        local ok_ga, dx, dy, dz = get_gps_point_ahead(veh, 480.0)
        if not ok_ga then
            dx = ap_dest_x or ap_wp_x or 0.0
            dy = ap_dest_y or ap_wp_y or 0.0
            dz = ap_dest_z or ap_wp_z or 0.0
        end
        if dx == 0.0 and dy == 0.0 then
            ap_overtake_style_applied = false
            ap_overtake_took_task = false
            return
        end
        local pass_style = bit32.bor(bit32.band(base_style, bit32.bnot(0x1)), 0x40004)
        if ap_speed_mode >= 3 then
            pass_style = bit32.bor(pass_style, 0x200)
        end
        local ok_ap = issue_autopilot_to_coord(veh, dx, dy, dz, pace, pass_style, no_limit)
        ap_overtake_took_task = ok_ap
        ap_overtake_style_applied = ok_ap
        return
    end

    local rx = ap_dest_x or ap_wp_x or 0.0
    local ry = ap_dest_y or ap_wp_y or 0.0
    local rz = ap_dest_z or ap_wp_z or 0.0
    if (ap_overtake_took_task or ap_overtake_style_applied) and (rx ~= 0.0 or ry ~= 0.0) then
        issue_autopilot_to_coord(veh, rx, ry, rz, pace, base_style, no_limit)
    end
    rt.ap_last_cruise_pace = pace
    rt.ap_cruise_sync_at_ms = now_ms + 2000.0
    ap_overtake_took_task = false
    ap_overtake_style_applied = false
end

local function stop_overtake(me: string?, veh: string?, reason: string?)
    if ap_overtake_dir == 0 and not ap_overtake_style_applied and not ap_steer_bias_active then
        return
    end
    set_steer_bias(veh, 0.0)
    ap_overtake_dir = 0
    rt.ap_overtake_ready_side = 0
    rt.ap_overtake_ready_since_ms = -1.0
    local st_rst: any = state
    st_rst.race_onc_on = false
    st_rst.race_onc_clear_at_ms = 0.0
    st_rst.race_onc_flip_at_ms = 0.0
    st_rst.race_onc_blk_since_ms = 0.0
    st_rst.wander_hold = false
    st_rst.wander_stop_since_ms = -1.0
    st_rst.wander_cd_until_ms = 0.0
    st_rst.vis_ov_armed_until_ms = 0.0
    st_rst.vis_ov_hold_until_ms = 0.0
    st_rst.vis_ov_max_until_ms = 0.0
    st_rst.hold_refresh_cd_ms = 0.0
    st_rst.hold_low_since_ms = -1.0
    st_rst.lane_blk_since_ms = -1.0
    st_rst.hold_used_onc = false
    if not rt.ap_corner_push_active then
        if me ~= nil and veh ~= nil then
            apply_overtake_style(me, veh, false)
        else
            ap_overtake_style_applied = false
        end
    end
    if reason ~= nil then
        vise.log("fsd: overtake ended (" .. reason .. ")")
    end
end

-- Checks if the lane-blinker NPC can safely be treated as stopped using radar data ONLY
-- (never calls GTA VI sphere natives, which can fault on half-initialized pool slots in VODKA).
local function side_lane_blinker_stopped(side_spd: number, my_speed: number, ahead_spd: number, lane_as: number): boolean
    if side_spd >= 0.0 then
        return side_spd < 1.0 -- exact adjacent vehicle speed from radar v1.2.0
    end
    if lane_as >= 0.0 and lane_as < 1.0 then
        return true
    end
    if my_speed < 1.5 and ahead_spd >= 0.0 and ahead_spd < 1.0 then
        return true
    end
    return false
end

local ap_onc_route_cache = {
    L = { at_ms = -1000.0, dist = -1.0, ok = true },
    R = { at_ms = -1000.0, dist = -1.0, ok = true },
}

-- Filters out false "oncoming" hits caused by our straight radar box sweeping across
-- the opposite carriageway of a curving divided highway or a parallel road.
-- Fail-safe: returns true (treat as real oncoming) whenever close (< 40 m) or GPS data is unavailable.
local function is_oncoming_on_our_route(veh: string, side: number, onc_dist: number): boolean
    if onc_dist < 40.0 or onc_dist > 220.0 then
        return true
    end
    local tag = if side == 1 then "L" else "R"
    local c = ap_onc_route_cache[tag]
    if (now_ms - c.at_ms) < 150.0 and math.abs(onc_dist - c.dist) < 15.0 then
        return c.ok
    end

    local sign = if side == 1 then -1.0 else 1.0
    local st: any = state
    local on_route = true
    local used_fast_pts = false

    -- Fast path: use ego-local polyline from fsd:gps (0..80 m ahead) with zero native calls.
    if gps_event_active() and onc_dist <= 80.0 and type(st.gps.pts) == "table" and #st.gps.pts >= 2 then
        local pts = st.gps.pts
        local target_lat = sign * 3.2
        local min_d = math.huge
        local max_fwd = -999.0
        for i = 1, #pts - 1 do
            local p0, p1 = pts[i], pts[i + 1]
            if type(p0) == "table" and type(p1) == "table" then
                local f0, l0 = tonumber(p0[1]) or 0.0, tonumber(p0[2]) or 0.0
                local f1, l1 = tonumber(p1[1]) or 0.0, tonumber(p1[2]) or 0.0
                if f1 > max_fwd then max_fwd = f1 end
                if f0 > max_fwd then max_fwd = f0 end
                local sf, sl = f1 - f0, l1 - l0
                local seg2 = sf * sf + sl * sl
                if seg2 >= 0.25 then
                    local t = clamp(((onc_dist - f0) * sf + (target_lat - l0) * sl) / seg2, 0.0, 1.0)
                    local df, dl = onc_dist - (f0 + sf * t), target_lat - (l0 + sl * t)
                    local d = math.sqrt(df * df + dl * dl)
                    if d < min_d then min_d = d end
                end
            end
        end
        if max_fwd >= onc_dist * 0.75 then
            used_fast_pts = true
            if min_d >= 8.5 then
                on_route = false
            end
        end
    end

    if not used_fast_pts then
        local ok_p, px, py = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        local ok_o, ox, oy = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, sign * 3.2, onc_dist, 0.0)
        if not ok_p or not ok_o or not is_finite(px) or not is_finite(py) or not is_finite(ox) or not is_finite(oy) then
            return true
        end
        local slot_found, raw_count, i_near, step, limit_idx = V2.gps_find_nearest(px, py, 3, nil, nil)
        if slot_found < 0 or raw_count < 3 then return true end

        local ok_0, prev_x, prev_y = read_gps_slot_point(slot_found, i_near)
        if not ok_0 then
            return true
        end
        local min_d = flat_dist(ox, oy, prev_x, prev_y)
        local acc = 0.0
        local max_acc = onc_dist + 45.0
        local cur = i_near
        local steps = 0
        while ((step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx)) and steps < 120 do
            cur += step
            steps += 1
            local ok_n, nx, ny = read_gps_slot_point(slot_found, cur)
            if ok_n then
                local seg = flat_dist(prev_x, prev_y, nx, ny)
                if seg >= 0.5 then
                    local sx, sy = nx - prev_x, ny - prev_y
                    local t = clamp(((ox - prev_x) * sx + (oy - prev_y) * sy) / (seg * seg), 0.0, 1.0)
                    local cx, cy = prev_x + sx * t, prev_y + sy * t
                    local d = flat_dist(ox, oy, cx, cy)
                    if d < min_d then
                        min_d = d
                    end
                    acc += seg
                    prev_x, prev_y = nx, ny
                    if acc >= max_acc then
                        break
                    end
                end
            end
        end

        if acc >= onc_dist * 0.75 and min_d >= 8.5 then
            on_route = false
            if cfg.debug_log and now_ms >= rt.ap_onc_ignore_log_ms then
                rt.ap_onc_ignore_log_ms = now_ms + 3000.0
                vise.log(string.format(
                    "fsd: ignored off-route oncoming on %s (%.0fm ahead, %.1fm off GPS)",
                    if side == 1 then "L" else "R",
                    onc_dist,
                    min_d
                ))
            end
        end
    end
    -- Also catch straight divided highways where a continuous guardrail/median barrier sits between lanes.
    -- Require BOTH probes blocked so a single pole or signpost never hides real oncoming traffic.
    if on_route and onc_dist >= 40.0 then
        local blocked_cnt = 0
        for _, py in ipairs({ 10.0, 22.0 }) do
            local ok_bp, bx, by, bz = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, sign * 3.4, py, 1.0)
            if ok_bp and is_finite(bx) and is_finite(by) and is_finite(bz) then
                local ok_blos, clear_blos = try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, bx, by, bz, 17)
                if ok_blos and clear_blos == false then
                    blocked_cnt += 1
                end
            end
        end
        if blocked_cnt >= 2 then
            on_route = false
            if now_ms >= rt.ap_onc_ignore_log_ms then
                rt.ap_onc_ignore_log_ms = now_ms + 3000.0
                vise.log(string.format(
                    "fsd: ignored barrier-separated oncoming on %s (%.0fm ahead)",
                    if side == 1 then "L" else "R",
                    onc_dist
                ))
            end
        end
    end
    c.at_ms = now_ms
    c.dist = onc_dist
    c.ok = on_route
    return on_route
end

local function lane_is_safe(side: number, my_speed: number, ahead_spd: number, allow_oncoming: boolean, veh: string, is_starting: boolean?, ignore_lead_side: boolean?): (boolean, boolean)
    -- side: 1 = left, -1 = right. Returns (safe_to_pass, blocked_by_oncoming).
    local is_left = side == 1
    local side_blocked = rnum(if is_left then "lsb" else "rsb", 1.0) >= 0.5
    if side_blocked and ignore_lead_side == true and is_left and ap_radar ~= nil and type(ap_radar.cars) == "table" then
        local side_spd_chk = rnum("ls", -1.0)
        if side_spd_chk <= my_speed + 2.0 then
            local lead_in_left = false
            local other_in_left = false
            for _, c in ipairs(ap_radar.cars) do
                if type(c) == "table" then
                    local cfwd = tonumber(c[1]) or 999.0
                    local clat = tonumber(c[2]) or 999.0
                    local cdir = tonumber(c[4]) or 0
                    local is_lead = (tonumber(c[5]) or 0) >= 0.5
                    local chl = tonumber(c[7]) or 2.4
                    if clat >= -5.0 and clat <= -1.35 and (cfwd + chl) >= -6.4 and (cfwd - chl) <= 22.0 then
                        if is_lead then
                            lead_in_left = true
                        elseif cdir ~= -1 then
                            other_in_left = true
                            break
                        end
                    end
                end
            end
            if lead_in_left and not other_in_left then
                side_blocked = false
            end
        end
    end
    local cross = rnum(if is_left then "lc" else "rc", 1.0) >= 0.5
    local onc_gap = rgap(if is_left then "log" else "rog", if is_left then "lod" else "rod", 5.0)
    local onc_spd = rnum(if is_left then "los" else "ros", -1.0)
    local lane_ag = rgap(if is_left then "lag" else "rag", if is_left then "lad" else "rad", 5.0)
    local lane_as = rnum(if is_left then "las" else "ras", -1.0)
    local ahead_blinker = rnum("ab", 0.0) -- 1 = car ahead signaling left, -1 = signaling right
    if ahead_blinker == 0.0 and now_ms < rt.ap_ab_until_ms then
        ahead_blinker = rt.ap_ab_val
    end
    local side_blinker = rnum(if is_left then "lb" else "rb", 0.0)
    if side_blinker == 0.0 and now_ms < (if is_left then rt.ap_lb_until_ms else rt.ap_rb_until_ms) then
        side_blinker = if is_left then rt.ap_lb_val else rt.ap_rb_val
    end
    local side_spd = rnum(if is_left then "ls" else "rs", -1.0)

    -- Ignore turn signals of cars that are standing still (e.g. waiting at a red light),
    -- so stopped cars do not block overtaking at traffic lights.
    if ahead_spd >= 0.0 and ahead_spd < 1.0 then
        ahead_blinker = 0.0
    end
    if side_blinker ~= 0.0 and side_lane_blinker_stopped(side_spd, my_speed, ahead_spd, lane_as) then
        side_blinker = 0.0
    end

    if side_blocked or cross then
        return false, false
    end
    -- NPC turn-signal awareness:
    --   * Never overtake on the side the car ahead is signaling to turn/merge into.
    --   * Never enter a side lane whose NPC is signaling to merge into our lane.
    if (is_left and ahead_blinker >= 0.5) or ((not is_left) and ahead_blinker <= -0.5) then
        return false, false
    end
    if (is_left and side_blinker <= -0.5) or ((not is_left) and side_blinker >= 0.5) then
        return false, false
    end
    -- Require clear real bumper-to-bumper room ahead in the target lane (+8 m hysteresis when starting).
    local need_gap = if lane_as >= 0.0 and lane_as < math.max(ahead_spd, 0.0) + 1.5 then 23.0 else 17.0
    if is_starting == true then
        need_gap += 8.0
    end
    if lane_ag <= need_gap and (lane_as < 0.0 or lane_as <= math.max(ahead_spd, 0.0) + 2.5) then
        return false, false
    end
    local onc_dist = rnum(if is_left then "lod" else "rod", 999.0)
    local onc_moving = onc_gap < 200.0 and (onc_spd > 1.5 or (onc_spd < 0.0 and onc_gap < 130.0))
    if onc_moving and not is_oncoming_on_our_route(veh, side, onc_dist) then
        onc_moving = false
    end
    local seen_onc_recently = (now_ms - (if is_left then rt.ap_last_oncoming_left_ms else rt.ap_last_oncoming_right_ms)) < 6000.0

    if not allow_oncoming then
        -- Street & Cruise: strictly legal (same-direction lanes only, never oncoming).
        if onc_moving or seen_onc_recently then
            return false, true
        end
        return true, false
    end

    -- Fast & Race: speed-based oncoming clearance using real bumper-to-bumper gap
    -- (+25 m / +0.8 s hysteresis when STARTING so borderline oncoming traffic never causes start-then-abort).
    if onc_moving then
        local est_onc = if onc_spd >= 0.0 then onc_spd else 18.0
        local safe_gap = if onc_spd >= 0.0 and onc_spd < 8.0
            then math.max(43.0, (my_speed + est_onc) * 2.4)
            else math.max(57.0, (my_speed + est_onc) * 2.5)
        if is_starting == true then
            safe_gap = if onc_spd >= 0.0 and onc_spd < 8.0
                then math.max(safe_gap + 20.0, (my_speed + est_onc) * 3.1)
                else math.max(safe_gap + 25.0, (my_speed + est_onc) * 3.3)
            -- Real pass-time check before leaving GPS mode when a real on-route oncoming car is visible.
            local ag_ahead = rgap("ag", "ad", 4.8)
            local ahead_len = rnum("al", 4.8)
            local my_len = rnum("ml", 4.8)
            local pass_dist = math.max(ag_ahead, 0.0) + ahead_len + my_len + 10.0
            local est_pass_spd = math.max(my_speed + 4.0, ahead_spd + 6.0)
            local rel_pass_spd = math.max(est_pass_spd - math.max(ahead_spd, 0.0), 3.0)
            local pass_time = clamp(pass_dist / rel_pass_spd, 2.8, 7.5)
            local need_onc_gap = (est_pass_spd + est_onc) * (pass_time + 1.0)
            safe_gap = math.max(safe_gap, need_onc_gap)
        end
        if onc_gap < safe_gap then
            return false, true
        end
    end
    return true, false
end

local detect_gps_turn: (veh: string, speed: number) -> (number, number)


local function stop_corner_push(me: string?, veh: string?, reason: string?)
    if not rt.ap_corner_push_active then
        rt.ap_corner_push_since_ms = -1.0
        return
    end
    rt.ap_corner_push_active = false
    rt.ap_corner_push_since_ms = -1.0
    rt.ap_corner_push_until_ms = 0.0
    rt.ap_corner_push_cd_ms = now_ms + 4500.0
    if me ~= nil and veh ~= nil then
        apply_overtake_style(me, veh, false)
    else
        ap_overtake_took_task = false
        ap_overtake_style_applied = false
    end
    if reason ~= nil then
        vise.log("fsd: corner push ended (" .. reason .. ")")
    end
end

local function update_corner_push(me: string, veh: string, speed: number): boolean
    if not radar_fresh() or not ap_using_gps or state.kind >= 3 or ap_parking or not cfg.on then
        stop_corner_push(me, veh, nil)
        return false
    end
    local my_speed = rnum("spd", speed)
    local r_ag = rgap("ag", "ad", 4.8)

    if rt.ap_corner_push_active then
        if r_ag < 7.0 then
            stop_corner_push(me, veh, "ahead_blocked")
            return false
        end
        if my_speed > 7.5 then
            stop_corner_push(me, veh, "rolling")
            return false
        end
        if now_ms >= rt.ap_corner_push_until_ms then
            stop_corner_push(me, veh, "done")
            return false
        end
        return true
    end

    if ap_speed_mode < 3 or ap_overtake_dir ~= 0 or now_ms < rt.ap_corner_push_cd_ms then
        rt.ap_corner_push_since_ms = -1.0
        return false
    end
    if my_speed >= 1.2 or r_ag <= 18.0 then
        rt.ap_corner_push_since_ms = -1.0
        return false
    end

    local turn_dir, turn_angle = detect_gps_turn(veh, speed)
    if turn_dir == 0 or turn_angle < 25.0 then
        rt.ap_corner_push_since_ms = -1.0
        return false
    end

    local is_left = turn_dir == 1
    local side_blk = rnum(if is_left then "lsb" else "rsb", 0.0) >= 0.5
    local side_spd = rnum(if is_left then "ls" else "rs", -1.0)
    local cross = rnum(if is_left then "lc" else "rc", 0.0) >= 0.5
    -- Only push past a corner blocker that is strictly confirmed STOPPED (< 3.6 km/h).
    if not side_blk or side_spd < 0.0 or side_spd >= 1.0 or cross then
        rt.ap_corner_push_since_ms = -1.0
        return false
    end
    if is_left then
        local onc_gap = rgap("log", "lod", 5.0)
        local onc_spd = rnum("los", -1.0)
        if onc_gap <= 35.0 and (onc_spd < 0.0 or onc_spd >= 1.0) then
            rt.ap_corner_push_since_ms = -1.0
            return false
        end
    end

    if rt.ap_corner_push_since_ms < 0.0 then
        rt.ap_corner_push_since_ms = now_ms
        return false
    end
    if (now_ms - rt.ap_corner_push_since_ms) < 1800.0 then
        return false
    end

    local ok_ga, dx, dy, dz = get_gps_point_ahead(veh, 120.0)
    if not ok_ga then
        dx = ap_dest_x or ap_wp_x or 0.0
        dy = ap_dest_y or ap_wp_y or 0.0
        dz = ap_dest_z or ap_wp_z or 0.0
    end
    if dx == 0.0 and dy == 0.0 then
        rt.ap_corner_push_since_ms = -1.0
        return false
    end

    local base_style = ap_base_gps_style(ap_speed_mode)
    local pass_style = bit32.bor(bit32.band(base_style, bit32.bnot(0x1)), 0x40004)
    local pace = math.min(ap_live_pace(veh, ap_speed_mode), 11.1)
    local ok_ap = issue_autopilot_to_coord(veh, dx, dy, dz, pace, pass_style, AP_MODE_NO_LIMIT[ap_speed_mode])
    if ok_ap then
        ap_overtake_took_task = true
        ap_overtake_started_ms = now_ms
        rt.ap_corner_push_active = true
        rt.ap_corner_push_since_ms = -1.0
        rt.ap_corner_push_until_ms = now_ms + 2400.0
        vise.log(string.format(
            "fsd: corner push -> %s (%.0f deg, stopped car %.1f km/h)",
            if is_left then "izquierda" else "derecha",
            turn_angle,
            side_spd * 3.6
        ))
        return true
    end
    rt.ap_corner_push_cd_ms = now_ms + 2000.0
    rt.ap_corner_push_since_ms = -1.0
    return false
end


local function reset_ap_tracking(car_x: number, car_y: number, wp_x: number, wp_y: number, dest_x: number, dest_y: number)
    local d = math.min(flat_dist(car_x, car_y, wp_x, wp_y), flat_dist(car_x, car_y, dest_x, dest_y))
    ap_closest_dist = d
    ap_progress_ref = d
    ap_no_progress_s = 0.0
    ap_progress_at_ms = 0.0
    ap_still_since_ms = -1.0
    ap_slow_zone = false
    local hdg_r = if state.car ~= nil then math.rad(V2.heading_deg(state.car)) else 0.0
    V2.stuck_reset(car_x, car_y, hdg_r, true)
end


local function reset_ap_state()
    local st: any = state
    if state.car ~= nil then
        set_steer_bias(state.car, 0.0)
    else
        ap_steer_bias_active = false
    end
    V2.esc_reset()
    st.race_aggr_live = nil
    st.race_aggr_hold_until_ms = 0.0
    rt.ap_near_stop_since_ms = -1.0
    ap_check_at = 0.0
    ap_parking = false
    ap_park_started_at = 0.0
    ap_park_force_stop = false
    ap_wp_x, ap_wp_y, ap_wp_z = nil, nil, nil
    ap_dest_x, ap_dest_y, ap_dest_z = nil, nil, nil
    ap_gps_slot = -1
    ap_using_gps = false
    ap_slow_zone = false
    ap_check_next_ms = 0.0
    ap_still_since_ms = -1.0
    ap_closest_dist = math.huge
    ap_progress_ref = math.huge
    ap_no_progress_s = 0.0
    ap_progress_at_ms = 0.0
    ap_prev_fx, ap_prev_fy = nil, nil
    ap_overtake_dir = 0
    rt.ap_overtake_ready_side = 0
    rt.ap_overtake_ready_since_ms = -1.0
    st.race_onc_on = false
    st.race_onc_clear_at_ms = 0.0
    st.race_onc_flip_at_ms = 0.0
    st.race_onc_blk_since_ms = 0.0
    st.wander_hold = false
    st.wander_stop_since_ms = -1.0
    st.wander_cd_until_ms = 0.0
    st.vis_ov_armed_until_ms = 0.0
    st.vis_ov_hold_until_ms = 0.0
    st.vis_ov_max_until_ms = 0.0
    ap_overtake_started_ms = 0.0
    ap_overtake_style_applied = false
    ap_overtake_took_task = false
    rt.ap_corner_push_active = false
    rt.ap_corner_push_since_ms = -1.0
    rt.ap_corner_push_until_ms = 0.0
    rt.ap_corner_push_cd_ms = 0.0
    rt.ap_near_turn_at_ms = 0.0
    rt.ap_near_turn_dir = 0
    rt.ap_near_turn_angle = 0.0
    ap_onc_route_cache.L.at_ms = -1000.0
    ap_onc_route_cache.L.dist = -1.0
    ap_onc_route_cache.L.ok = true
    ap_onc_route_cache.R.at_ms = -1000.0
    ap_onc_route_cache.R.dist = -1.0
    ap_onc_route_cache.R.ok = true
    ap_blinker_at = 0.0
    ap_blinker_hold_until = 0.0
    rt.ap_exit_check_at_ms = 0.0
    rt.ap_exit_dir = 0
    rt.ap_exit_angle = 0.0
    rt.ap_exit_dist = 999.0
    rt.ap_last_cruise_pace = -1.0
    rt.ap_cruise_sync_at_ms = 0.0
    rt.ap_light_guard_until_ms = 0.0
    rt.ap_tl_still_since_ms = -1.0
    rt.ap_hit_until_ms = 0.0
    rt.ap_rev_log_at_ms = 0.0
    st.hold_refresh_cd_ms = 0.0
    st.hold_low_since_ms = -1.0
    st.lane_blk_since_ms = -1.0
    st.hold_used_onc = false
    st.gps_pending_since_ms = -1.0
    st.stuck_reissue_cd_ms = 0.0
    st.ui_braking = false
    st.air_landing = false
    st.air_land_started_ms = 0.0
    st.boat_find_water = false
    st.prev_road_cap = -1.0
    st.ease_drop_until_ms = 0.0
    st.stuck.known = false
    st.stuck.nowhere = 0.0
    st.stuck.waited = 0.0
    st.stuck.queued = 0.0
    st.stuck.step = 0
    st.stuck.began = true
end

local function remaining_route_dist(px: number, py: number, pz: number): (number, boolean)
    local st: any = state
    if gps_event_active() then
        local rem = tonumber(st.gps.rem_m)
        local gdz = tonumber(st.gps.dz)
        if is_finite(rem) and rem >= 0.0 then
            local z_ok = (not is_finite(gdz)) or math.abs(pz - gdz) < 10.0
            return rem, z_ok
        end
    end
    local d_wp = if ap_wp_x ~= nil and ap_wp_y ~= nil then flat_dist(px, py, ap_wp_x, ap_wp_y) else math.huge
    local d_dest = if ap_dest_x ~= nil and ap_dest_y ~= nil then flat_dist(px, py, ap_dest_x, ap_dest_y) else d_wp
    local z_ok = (ap_wp_z == nil) or math.abs(pz - ap_wp_z) < 10.0
    return math.min(d_wp, d_dest), z_ok
end

local function lost_way(left: number, speed: number): boolean
    local dt_s = if ap_progress_at_ms > 0.0 then math.min((now_ms - ap_progress_at_ms) / 1000.0, 1.0) else 0.0
    ap_progress_at_ms = now_ms
    if left < ap_closest_dist then
        ap_closest_dist = left
    end
    if left < ap_progress_ref - AP_PROGRESS_STEP then
        ap_progress_ref = left
        ap_no_progress_s = 0.0
    elseif speed >= 3.0 then
        ap_no_progress_s += dt_s
    end
    if ap_no_progress_s >= AP_NO_PROGRESS_S then
        vise.log(string.format("fsd: %.0fs driving without getting closer (%.0fm left, %.0fm best)", ap_no_progress_s, left, ap_closest_dist))
        return true
    end
    if ap_closest_dist < AP_SLOW_ZONE_DIST and left > ap_closest_dist + AP_PAST_END_DIST then
        vise.log(string.format("fsd: drove past destination end (%.0fm left, %.0fm best)", left, ap_closest_dist))
        return true
    end
    return false
end

local function apply_driver_stats(me: string, mode: number)
    local st: any = state
    st.race_aggr_live = nil
    st.race_aggr_hold_until_ms = 0.0
    try_call("PED::SET_DRIVER_ABILITY", "h,f32->", me, 1.0)
    try_call("PED::SET_DRIVER_AGGRESSIVENESS", "h,f32->", me, AP_MODE_AGGR[mode] or 0.0)
end

local function give_drive_task(me: string, veh: string, dest_x: number, dest_y: number, dest_z: number, mode: number, use_gps: boolean, dest_src: string?): boolean
    local pace = ap_live_pace(veh, mode)
    local no_limit = AP_MODE_NO_LIMIT[mode]
    apply_driver_stats(me, mode)

    if state.kind == 3 then
        try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        local ok_bm = try_call(
            "TASK::_TASK_VEHICLE_SAIL_TO_COORD",
            "h,h,v3,f32,i32->",
            me,
            veh,
            dest_x,
            dest_y,
            dest_z,
            pace,
            15
        )
        ap_using_gps = ok_bm
        vise.log(string.format(
            "fsd: boat_sail -> (%.1f, %.1f, %.1f) src=%s pace=%.1f sig=h,h,v3,f32,i32 flags=15 ok=%s",
            dest_x,
            dest_y,
            dest_z,
            dest_src or "reissue",
            pace,
            tostring(ok_bm)
        ))
        return ok_bm
    end

    if state.kind == 4 then
        try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        local halt = clamp(tonumber(cfg.heli_alt) or V2.HELI_CRUISE_ALT, 30.0, 350.0)
        local ok_hm = try_call(
            "TASK::TASK_HELI_MISSION",
            "h,h,h,h,v3,i32,f32,f32,f32,i32,f32,i32,v3,v3->",
            me,
            veh,
            ZERO_HANDLE,
            ZERO_HANDLE,
            dest_x,
            dest_y,
            dest_z + halt,
            V2.MISSION_GOTO,
            pace,
            20.0,
            -1.0,
            math.floor(halt),
            halt,
            0,
            0.0,
            0.0,
            0.0,
            0.0,
            0.0,
            0.0
        )
        ap_using_gps = ok_hm
        vise.log(string.format(
            "fsd: heli_mission -> (%.1f, %.1f, %.1f) src=%s pace=%.1f alt=+%.0fm ok=%s",
            dest_x,
            dest_y,
            dest_z + halt,
            dest_src or "reissue",
            pace,
            halt,
            tostring(ok_hm)
        ))
        return ok_hm
    end

    if state.kind == 5 then
        try_call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", veh, true, true, false)
        local ok_pm = try_call(
            "TASK::TASK_PLANE_MISSION",
            "h,h,h,h,v3,i32,f32,f32,f32,i32,v3,v3->",
            me,
            veh,
            ZERO_HANDLE,
            ZERO_HANDLE,
            dest_x,
            dest_y,
            dest_z + V2.PLANE_CRUISE_ALT,
            V2.MISSION_GOTO,
            pace,
            50.0,
            -1.0,
            300,
            0.0,
            0.0,
            0.0,
            0.0,
            0.0,
            0.0
        )
        ap_using_gps = ok_pm
        vise.log(string.format(
            "fsd: plane_mission -> (%.1f, %.1f, %.1f) src=%s pace=%.1f alt=+%.0fm ok=%s",
            dest_x,
            dest_y,
            dest_z + V2.PLANE_CRUISE_ALT,
            dest_src or "reissue",
            pace,
            V2.PLANE_CRUISE_ALT,
            tostring(ok_pm)
        ))
        return ok_pm
    end

    if use_gps then
        local style_num = ap_base_gps_style(mode)
        local full_style = bit32.bor(style_num, K_GPS_ROUTE)
        local st_g: any = state
        local ok_at = issue_autopilot_to_coord(veh, dest_x, dest_y, dest_z, pace, style_num, no_limit)
        if ok_at then
            rt.ap_last_cruise_pace = pace
            rt.ap_cruise_sync_at_ms = now_ms + 2000.0
            ap_using_gps = true
            st_g.wander_hold = false
            st_g.wander_stop_since_ms = -1.0
            vise.log(string.format(
                "fsd: autopilot_cruise -> (%.1f, %.1f, %.1f) src=%s mode=%s pace=%.1f style=0x%016X aggr=%.2f",
                dest_x,
                dest_y,
                dest_z,
                dest_src or "reissue",
                AP_MODE_NAMES[mode],
                pace,
                full_style,
                AP_MODE_AGGR[mode] or 0.0
            ))
            return true
        end
    end

    ap_using_gps = false
    vise.log(string.format(
        "fsd: gps_cruise unavailable/failed (use_gps=%s src=%s mode=%s) — fallback disabled",
        tostring(use_gps),
        dest_src or "reissue",
        AP_MODE_NAMES[mode]
    ))
    return false
end

-- Verified GTA VI 1.0.2.1 light-channel hashes for VEHICLE::_SET_LIGHTS_STATE / _GET_LIGHTS_STATE
local LIGHT_HASH_INDICATOR_LEFT = 0xE91D4563
local LIGHT_HASH_INDICATOR_RIGHT = 0xF9C8D7FC
local LIGHT_HASH_HAZARD = 0x45497C0D

local function set_ap_blinker(veh: string?, dir: number, reason: string?)
    if dir == ap_blinker then
        return
    end
    local live_l: any = "n/a"
    local live_r: any = "n/a"
    if veh ~= nil then
        -- Match FasterMP's verified write_indicators order: clear mutually-exclusive channels first.
        if dir == 1 then
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_HAZARD, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_RIGHT, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_LEFT, true, 0, 0)
        elseif dir == -1 then
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_HAZARD, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_LEFT, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_RIGHT, true, 0, 0)
        else
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_HAZARD, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_LEFT, false, 0, 0)
            try_call("VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", veh, LIGHT_HASH_INDICATOR_RIGHT, false, 0, 0)
        end
        local ok_l, vl = try_call("VEHICLE::_GET_LIGHTS_STATE", "h,u32->b", veh, LIGHT_HASH_INDICATOR_LEFT)
        local ok_r, vr = try_call("VEHICLE::_GET_LIGHTS_STATE", "h,u32->b", veh, LIGHT_HASH_INDICATOR_RIGHT)
        if ok_l then
            live_l = tostring(vl)
        end
        if ok_r then
            live_r = tostring(vr)
        end
    end
    ap_blinker = dir
    if dir ~= 0 then
        ap_blinker_hold_until = now_ms + 1200.0
    end
    vise.log(string.format(
        "fsd: blinker %s%s [live L=%s R=%s]",
        if dir == 1 then "LEFT" elseif dir == -1 then "RIGHT" else "OFF",
        if reason ~= nil then (" (" .. reason .. ")") else "",
        live_l,
        live_r
    ))
end

detect_gps_turn = function(veh: string, speed: number): (number, number)
    local st: any = state
    -- Prefer GTA VI's native turn instruction stream from fsd:gps (zero curve chatter!).
    if gps_event_active() and st.gps.instr_ok == true then
        local t = st.gps.turn
        if type(t) == "table" then
            local code = math.floor(tonumber(t.code) or 0)
            local side = math.floor(tonumber(t.side) or 0)
            local td = tonumber(t.dist_m) or 999.0
            local ta = tonumber(t.ang) or 0.0
            local turn_range = clamp(35.0 + speed * 2.2, 40.0, 110.0)
            -- Real turns only (exclude code 3 "Keep left/right" highway forks) and require >= 18 deg angle.
            if (code == 2 or code == 4 or code == 5 or code == 6) and (side == 1 or side == 2) and td <= turn_range then
                if ta <= 0.0 then ta = if code == 6 then 160.0 elseif code == 2 then 80.0 else 45.0 end
                if ta >= 18.0 or code == 6 then
                    return (if side == 2 then 1 else -1), ta
                end
            end
        end
        return 0, 0.0
    end

    -- Geometric fallback ONLY when native instructions are unavailable (Slots 0/1 only, >=35°, <=155°).
    local ok_pos, px, py, _pz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    if not ok_pos or not is_finite(px) or not is_finite(py) then
        return 0, 0.0
    end
    local ok_fw, fw_x, fw_y = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    local slot_found, raw_count, i_near_raw, step, limit_idx = V2.gps_find_nearest(
        px, py, 3,
        if ok_fw and is_finite(fw_x) then fw_x else nil,
        if ok_fw and is_finite(fw_y) then fw_y else nil
    )
    if slot_found < 0 or raw_count <= 3 then
        return 0, 0.0
    end

    local look_dist = clamp(28.0 + speed * 1.3, 30.0, 72.0)
    local p0_ok, p0x, p0y = read_gps_slot_point(slot_found, i_near_raw)
    if not p0_ok then
        return 0, 0.0
    end
    local route: { { x: number, y: number, d: number } } = { { x = p0x, y = p0y, d = 0.0 } }
    local acc = 0.0
    local cur = i_near_raw
    local prev_x, prev_y = p0x, p0y
    while ((step == 1 and cur < limit_idx) or (step == -1 and cur > limit_idx)) and #route < 60 do
        cur += step
        local ok_n, nx, ny = read_gps_slot_point(slot_found, cur)
        if ok_n then
            local seg = flat_dist(prev_x, prev_y, nx, ny)
            if seg >= 1.0 then
                acc += seg
                prev_x, prev_y = nx, ny
                table.insert(route, { x = nx, y = ny, d = acc })
                if acc >= look_dist then
                    break
                end
            end
        end
    end
    if #route < 3 or acc < 20.0 then
        return 0, 0.0
    end

    -- Compare route's own near tangent (0..12 m) against upcoming tangent (12 m..look_dist).
    local i_mid = 2
    for i = 2, #route do
        i_mid = i
        if route[i].d >= 12.0 then break end
    end
    local bx, by = route[i_mid].x - route[1].x, route[i_mid].y - route[1].y
    local fx, fy = route[#route].x - route[i_mid].x, route[#route].y - route[i_mid].y
    local blen = math.sqrt(bx * bx + by * by)
    local flen = math.sqrt(fx * fx + fy * fy)
    if blen < 4.0 or flen < 6.0 then
        return 0, 0.0
    end
    local bux, buy = bx / blen, by / blen
    local fux, fuy = fx / flen, fy / flen
    local cross = bux * fuy - buy * fux
    local dot = bux * fux + buy * fuy
    local angle_deg = math.deg(math.atan2(math.abs(cross), dot))
    if angle_deg > 155.0 then
        return 0, angle_deg
    elseif angle_deg >= 35.0 then
        return (if cross > 0.0 then 1 else -1), angle_deg
    elseif angle_deg < 18.0 then
        return 0, angle_deg
    end
    return ap_blinker, angle_deg
end

-- ---- stopped-car escape geometry & traffic helpers (stored on V2: zero top-level locals) -------------------
V2.esc_road_basis = function(veh: string): (boolean, number, number, number, number, number, number, number, number, boolean)
    local ok_c, cx, cy, cz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local ok_f, efx, efy, efz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    if not ok_c or not ok_f or not is_finite(cx) or not is_finite(cy) or not is_finite(cz)
        or not is_finite(efx) or not is_finite(efy) or not is_finite(efz) then
        return false, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, -1.0, 0.0, false
    end
    local fl = math.sqrt(efx * efx + efy * efy)
    if fl < 0.01 then return false, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, -1.0, 0.0, false end
    local ux, uy = efx / fl, efy / fl
    local rx, ry = uy, -ux
    local rfx, rfy, has_gps_tan = ux, uy, false
    local st: any = state
    if gps_event_active() and type(st.gps.pts) == "table" and #st.gps.pts >= 3 then
        local pts = st.gps.pts
        local p0, p1 = pts[1], nil
        for i = 2, #pts do
            local pt = pts[i]
            if type(pt) == "table" and (tonumber(pt[1]) or 0.0) >= 8.0 then
                p1 = pt
                if (tonumber(pt[1]) or 0.0) >= 12.0 then break end
            end
        end
        if type(p0) == "table" and type(p1) == "table" then
            local df = (tonumber(p1[1]) or 0.0) - (tonumber(p0[1]) or 0.0)
            local dl = (tonumber(p1[2]) or 0.0) - (tonumber(p0[2]) or 0.0)
            local dlen = math.sqrt(df * df + dl * dl)
            if dlen >= 5.0 and df > 0.0 and (df / dlen) >= 0.90 then
                local tf, tl = df / dlen, dl / dlen
                local tx, ty = tf * ux + tl * rx, tf * uy + tl * ry
                local tlen = math.sqrt(tx * tx + ty * ty)
                if tlen > 0.01 then rfx, rfy, has_gps_tan = tx / tlen, ty / tlen, true end
            end
        end
    end
    if not has_gps_tan then
        local slot_f, raw_cnt, i_near, step, lim_i = V2.gps_find_nearest(cx, cy, 3, ux, uy)
        if slot_f >= 0 and raw_cnt > 3 then
            local ok0, x0, y0 = read_gps_slot_point(slot_f, i_near)
            if ok0 then
                local cur, acc, gx, gy = i_near, 0.0, x0, y0
                local px0, py0 = x0, y0
                while ((step == 1 and cur < lim_i) or (step == -1 and cur > lim_i)) and acc < 14.0 do
                    cur += step
                    local okn, nx, ny = read_gps_slot_point(slot_f, cur)
                    if okn then
                        acc += flat_dist(px0, py0, nx, ny)
                        px0, py0, gx, gy = nx, ny, nx, ny
                    end
                end
                local tx, ty = gx - x0, gy - y0
                local tlen = math.sqrt(tx * tx + ty * ty)
                if tlen >= 5.0 and ((tx * ux + ty * uy) / tlen) >= 0.90 then
                    rfx, rfy, has_gps_tan = tx / tlen, ty / tlen, true
                end
            end
        end
    end
    return true, cx, cy, cz, rfx, rfy, rfy, -rfx, clamp(efz, -0.25, 0.25), has_gps_tan
end

V2.esc_rear_clear = function(veh: string, min_car_m: number?): (boolean, string)
    local need_m = min_car_m or 2.8
    if radar_car_behind(need_m) then
        return false, string.format("rear_car(%.1fm)", rgap("bg", "bd", 4.8))
    end
    local my_hl = rnum("ml", 4.8) * 0.5
    local cy_back = -(my_hl + clamp(need_m, 0.9, 3.2))
    local sy_back = -(my_hl + clamp(need_m * 0.8, 0.7, 2.6))
    for _, pt in ipairs({ { -0.75, sy_back }, { 0.0, cy_back }, { 0.75, sy_back } }) do
        local ok_p, wx, wy_w, wz = try_call("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", "h,v3->v3", veh, pt[1], pt[2], 0.75)
        if ok_p and is_finite(wx) and is_finite(wy_w) and is_finite(wz) then
            local ok_los, clr = try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, wx, wy_w, wz, 17)
            if ok_los and clr == false then return false, "rear_wall" end
        end
    end
    return true, "ok"
end

V2.esc_check_road = function(veh: string, side: number): (boolean, number, string)
    local ok_b, cx, cy, cz, rfx, rfy, rrx, rry, pitch, has_gps_tan = V2.esc_road_basis(veh)
    if not ok_b then return false, 3.6, "no_pose" end
    local ok_g0, g0 = V2.probe_ground_z(cx, cy, cz + 1.4)
    local ref_gz = if ok_g0 then g0 else (cz - 0.55)
    local lats = if ap_speed_mode >= 3 then { 3.2, 3.8, 4.6, 5.6 } else { 3.2, 3.8, 4.2 }
    local min_lat = (rnum("mw", 2.0) + rnum("aw", 2.0)) * 0.5 + (if has_gps_tan then 1.25 else (1.65 + 0.14 * math.max(0.0, rnum("al", 4.8) - 5.0)))
    local last_why = "off"
    for _, lat_mag in ipairs(lats) do
        if lat_mag < min_lat then continue end
        local lat_r = if side == 1 then -lat_mag else lat_mag
        local exp_mz = ref_gz + 1.5 * pitch
        local curb_blk = false
        for _, frac in ipairs({ 0.50, 0.72 }) do
            local ok_gm, gmz, gmnz = V2.probe_ground_z(cx + rfx * 1.5 + rrx * (lat_r * frac), cy + rfy * 1.5 + rry * (lat_r * frac), exp_mz + 1.6)
            if ok_g0 and ok_gm and (math.abs(gmz - exp_mz) > 0.16 or gmnz < 0.88) then
                curb_blk = true; break
            end
        end
        if curb_blk then last_why = string.format("curb@%.1f", lat_mag); break end
        -- Low flag-17 LOS (ref_gz + 0.40) all the way to lat_r catches Jersey barriers (<=0.72 m), raised medians & hedges even from tall SUVs.
        local low_blk = false
        for _, py in ipairs({ 0.5, 4.5 }) do
            local ok_mlos, mclr = try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, cx + rfx * py + rrx * lat_r, cy + rfy * py + rry * lat_r, ref_gz + py * pitch + 0.40, 17)
            if ok_mlos and mclr == false then low_blk = true; break end
        end
        if low_blk then last_why = string.format("wall@%.1f", lat_mag); break end
        local on_cnt, bad_g = 0, 0
        for _, py in ipairs({ 1.0, 4.5, 9.0 }) do
            local wx, wy = cx + rfx * py + rrx * lat_r, cy + rfy * py + rry * lat_r
            local exp_z = ref_gz + py * pitch
            local ok_g, gz, nz = V2.probe_ground_z(wx, wy, exp_z + 1.6)
            if ok_g0 and ok_g and (math.abs(gz - exp_z) > 0.50 or nz < 0.86) then bad_g += 1 end
            local ok_rd, on_rd = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", wx, wy, if ok_g then (gz + 0.1) else (exp_z + 0.2))
            if ok_rd and on_rd == true then on_cnt += 1 end
        end
        if on_cnt < 2 then
            if last_why == "off" or string.sub(last_why, 1, 3) == "off" then
                last_why = string.format("off@%.1f(%d/3)", lat_mag, on_cnt)
            end
        elseif bad_g > 0 then
            last_why = string.format("ground@%.1f", lat_mag)
        else
            local wall_blk = false
            for _, py in ipairs({ 0.5, 4.5 }) do
                local ok_los, clr = try_call("ENTITY::HAS_ENTITY_CLEAR_LOS_TO_COORD", "h,v3,i32->b", veh, cx + rfx * py + rrx * lat_r, cy + rfy * py + rry * lat_r, ref_gz + py * pitch + 0.95, 17)
                if ok_los and clr == false then wall_blk = true; break end
            end
            if wall_blk then last_why = string.format("wall@%.1f", lat_mag)
            else return true, lat_mag, string.format("ok@%.1f(%d/3)", lat_mag, on_cnt) end
        end
    end
    return false, 3.6, last_why
end

V2.esc_live_oncoming = function(side: number, lat_mag: number, min_gap_m: number, cars_max_m: number, cx: number?, cy: number?, ux: number?, uy: number?, rel_fwd: number?): (boolean, string)
    local is_left = side == 1
    local outer_onc = lat_mag + 2.5
    local use_road = (cx ~= nil and cy ~= nil and ux ~= nil and uy ~= nil and rel_fwd ~= nil)
    if ap_radar ~= nil and type(ap_radar.cars) == "table" then
        local esc = V2.esc
        local erx, ery = if use_road then (uy :: number) else 0.0, if use_road then -(ux :: number) else 0.0
        local rlx, rly = -esc.fy, esc.fx
        for _, c in ipairs(ap_radar.cars) do
            if type(c) == "table" and (tonumber(c[4]) or 0) == -1 then
                local cfwd, clat, chl = tonumber(c[1]) or 999.0, tonumber(c[2]) or 999.0, tonumber(c[7]) or 2.4
                if use_road then
                    local wx = (cx :: number) + (ux :: number) * cfwd + erx * clat
                    local wy = (cy :: number) + (uy :: number) * cfwd + ery * clat
                    local car_rf = (wx - esc.ox) * esc.fx + (wy - esc.oy) * esc.fy
                    local car_rl = (wx - esc.ox) * rlx + (wy - esc.oy) * rly -- +LEFT / -RIGHT in road frame
                    local in_onc = if is_left then (car_rl >= 1.2 and car_rl <= outer_onc) else (car_rl >= -outer_onc and car_rl <= -1.2)
                    if in_onc and (car_rf + chl) >= ((rel_fwd :: number) - 4.0) and (car_rf - chl) <= ((rel_fwd :: number) + cars_max_m) then
                        return true, string.format("onc_car(%.0fm)", math.max(0.0, car_rf - chl - (rel_fwd :: number)))
                    end
                else
                    local in_onc = if is_left then (clat >= -outer_onc and clat <= -1.2) else (clat >= 1.2 and clat <= outer_onc)
                    if in_onc and (cfwd + chl) >= -4.0 and (cfwd - chl) <= cars_max_m then
                        return true, string.format("onc_car(%.0fm)", math.max(0.0, cfwd - chl))
                    end
                end
            end
        end
    end
    -- Also catch ego-ahead oncoming directly during yawed maneuver (ignore a stopped wrong-way obstacle right at our bumper).
    if use_road and rnum("asd", 0.0) <= -0.5 then
        local ag_o = rgap("ag", "ad", 4.8)
        local as_o = rnum("as", -1.0)
        if ag_o < min_gap_m and (as_o >= 1.5 or as_o < 0.0 or ag_o > 8.0) then
            return true, string.format("onc_ahead(%.0fm)", ag_o)
        end
    end
    local onc_gap = rgap(if is_left then "log" else "rog", if is_left then "lod" else "rod", 5.0)
    local onc_spd = rnum(if is_left then "los" else "ros", -1.0)
    if onc_gap < 200.0 then
        if onc_spd >= 0.0 and onc_spd < 1.0 then
            if onc_gap < math.max(min_gap_m * 0.35, 24.0) then
                return true, string.format("onc_stop(%.0fm)", onc_gap)
            end
        else
            local est_onc = if onc_spd >= 1.0 then onc_spd else 18.0
            local req_gap = clamp(math.max(min_gap_m, (est_onc + 7.0) * 5.0), min_gap_m, 155.0)
            if onc_gap < req_gap then
                return true, string.format("onc_close(%.0fm)", onc_gap)
            end
        end
    end
    return false, "clear"
end

V2.esc_lane_ok = function(veh: string, side: number, obs_clear_est: number): (boolean, number, string, boolean)
    local is_left = side == 1
    local road_ok, lat_mag, road_why = V2.esc_check_road(veh, side)
    if not road_ok then return false, lat_mag, road_why, false end
    local outer_lat, seen_onc_car, side_vis_explains = lat_mag + 1.8, false, false
    local my_hl = rnum("ml", 4.8) * 0.5
    if ap_radar ~= nil and type(ap_radar.cars) == "table" then
        local need_ahead = math.max(obs_clear_est + 10.0, 24.0)
        local need_cross = math.max(obs_clear_est + 4.0, 16.0)
        for _, c in ipairs(ap_radar.cars) do
            if type(c) == "table" then
                local is_lead = (tonumber(c[5]) or 0) >= 0.5
                local cfwd, clat = tonumber(c[1]) or 999.0, tonumber(c[2]) or 999.0
                local cdir, chl = tonumber(c[4]) or 0, tonumber(c[7]) or 2.4
                local in_sb_box = if is_left then (clat >= -5.0 and clat <= -1.35) else (clat >= 1.35 and clat <= 5.0)
                if in_sb_box and (cfwd + chl) >= -(my_hl + 4.0) and (cfwd - chl) <= (my_hl + 18.0) then
                    side_vis_explains = true
                end
                if not (is_lead and math.abs(clat) < 1.45) then
                    local in_side = if is_left then (clat >= -outer_lat and clat <= -1.25) else (clat >= 1.25 and clat <= outer_lat)
                    if in_side then
                        if cdir == 1 and (cfwd + chl) >= -6.5 and (cfwd - chl) <= need_ahead then return false, lat_mag, "side_car", false end
                        if cdir == 0 and (cfwd + chl) >= -4.0 and (cfwd - chl) <= need_cross then return false, lat_mag, "cross", false end
                    end
                    if cdir == 0 and cfwd >= 0.0 and cfwd <= 14.0 and math.abs(clat) <= 1.45 then
                        return false, lat_mag, "cross", false
                    end
                    if cdir == -1 then
                        local in_wide = if is_left then (clat >= -(lat_mag + 2.5) and clat <= -1.2) else (clat >= 1.2 and clat <= (lat_mag + 2.5))
                        if in_wide and (cfwd + chl) >= -4.0 and (cfwd - chl) <= 65.0 then seen_onc_car = true end
                    end
                end
            end
        end
    end
    -- Catch fast rear-approaching traffic behind kVisMinFwdM (-4 m) that sets lsb/rsb without appearing in cars[].
    local side_blk = rnum(if is_left then "lsb" else "rsb", 0.0) >= 0.5
    if side_blk and lat_mag <= 4.8 and not side_vis_explains then
        return false, lat_mag, "side_car", false
    end
    local st: any = state
    local onc_gap = rgap(if is_left then "log" else "rog", if is_left then "lod" else "rod", 5.0)
    local seen_onc_recent = (now_ms - (if is_left then rt.ap_last_oncoming_left_ms else rt.ap_last_oncoming_right_ms)) < 8000.0
    local roads_fresh = (now_ms - (tonumber(st.roads_at_ms) or -10000.0)) < 4000.0
    local road_lanes = tonumber(st.road_lanes) or 2
    local is_onc_lane = seen_onc_car or seen_onc_recent or (onc_gap < 200.0) or (lat_mag >= 4.4)
        or (is_left and roads_fresh and (road_lanes == 1 or (st.road_lat_ok == true and (tonumber(st.road_ego_lat) or 0.0) < 0.4)))
    if ap_speed_mode <= 2 then
        if is_onc_lane then return false, lat_mag, "onc_legal", true end
        return true, lat_mag, road_why, false
    end
    local onc_threat, onc_why = V2.esc_live_oncoming(side, lat_mag, 90.0, 65.0)
    if onc_threat then return false, lat_mag, onc_why, true end
    return true, lat_mag, road_why, is_onc_lane
end

V2.esc_pose = function(veh: string): (boolean, number, number, number, number, number, number, number)
    local esc = V2.esc
    local ok_c, cx, cy = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local ok_f, fx, fy = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    if not ok_c or not ok_f or not is_finite(cx) or not is_finite(cy) or not is_finite(fx) or not is_finite(fy) then
        return false, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0
    end
    local fl = math.max(0.001, math.sqrt(fx * fx + fy * fy))
    local ux, uy = fx / fl, fy / fl
    local rx, ry = cx - esc.ox, cy - esc.oy
    local rel_fwd = rx * esc.fx + ry * esc.fy
    local rel_lat = rx * (-esc.fy) + ry * esc.fx
    return true, rel_fwd, rel_lat, V2.angle_diff(math.atan2(uy, ux), esc.start_hdg), cx, cy, ux, uy
end

V2.esc_new_obstacle_ahead = function(cx: number, cy: number, ux: number, uy: number, max_fwd: number): boolean
    if ap_radar == nil or type(ap_radar.cars) ~= "table" then return false end
    local esc, erx, ery = V2.esc, uy, -ux
    local my_hl = esc.ml_init * 0.5
    for _, c in ipairs(ap_radar.cars) do
        if type(c) == "table" then
            local cfwd, clat, chl = tonumber(c[1]) or 999.0, tonumber(c[2]) or 999.0, tonumber(c[7]) or 2.4
            local b_gap = cfwd - chl - my_hl
            if b_gap >= -0.5 and b_gap <= max_fwd and math.abs(clat) <= 1.45 then
                local wx, wy = cx + ux * cfwd + erx * clat, cy + uy * cfwd + ery * clat
                if ((wx - esc.obs_x) * (wx - esc.obs_x) + (wy - esc.obs_y) * (wy - esc.obs_y)) > 10.24 then
                    return true
                end
            end
        end
    end
    return false
end

V2.esc_orig_lane_clear = function(cx: number, cy: number, ux: number, uy: number, rel_fwd: number): boolean
    if ap_radar == nil or type(ap_radar.cars) ~= "table" then return true end
    local esc, erx, ery = V2.esc, uy, -ux
    local rlx, rly = -esc.fy, esc.fx
    for _, c in ipairs(ap_radar.cars) do
        if type(c) == "table" then
            local cfwd, clat, chl = tonumber(c[1]) or 999.0, tonumber(c[2]) or 999.0, tonumber(c[7]) or 2.4
            local wx, wy = cx + ux * cfwd + erx * clat, cy + uy * cfwd + ery * clat
            local car_rf = (wx - esc.ox) * esc.fx + (wy - esc.oy) * esc.fy
            local car_rl = (wx - esc.ox) * rlx + (wy - esc.oy) * rly
            if math.abs(car_rl) <= 1.65 and (car_rf + chl) >= (rel_fwd - 3.5) and (car_rf - chl) <= (rel_fwd + 14.0) then
                return false
            end
        end
    end
    return true
end

-- ---- main tick ---------------------------------------------------------------------------------------------
local function drive(dt: number)
    local on = cfg.on

    local ok_me, me = try_call("PLAYER::PLAYER_PED_ID", "->h")
    if not ok_me or not vise.native.handle_valid(me) then
        return
    end

    local ok_dead, is_dead = try_call("ENTITY::IS_ENTITY_DEAD", "h->b", me)
    local ok_fade, is_faded = try_call("CAMERA::IS_SCREEN_FADED_OUT", "->b")
    local ok_cut, is_cut = try_call("ANIMSCENE::_IS_CUTSCENE_PLAYING", "->b")
    if (ok_dead and is_dead == true) or (ok_fade and is_faded == true) or (ok_cut and is_cut == true) then
        if state.auto ~= 0 then
            if state.car ~= nil then
                set_steer_bias(state.car, 0.0)
                set_ap_blinker(state.car, 0)
                try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", state.car, false)
                try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", state.car, false)
            end
            reset_ap_state()
            state.auto = 0
            ui_status_id = "off"
        end
        return
    end

    local veh: string? = nil
    local ok_v, raw_v = try_call("PED::GET_VEHICLE_PED_IS_USING", "h,b->h", me, false)
    if ok_v and vise.native.handle_valid(raw_v) then
        local ok_ex, exists = try_call("ENTITY::DOES_ENTITY_EXIST", "h->b", raw_v)
        if ok_ex and exists == true then
            -- Only manage a vehicle the player is driving (empty driver seat counts as driving).
            local ok_d, driver = try_call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", raw_v, -1)
            if ok_d and vise.native.handle_valid(driver) and driver ~= me then
                veh = nil
            else
                veh = raw_v
            end
        end
    end

    local fresh = veh ~= state.car
    if fresh then
        local old_car = state.car
        if old_car ~= nil then
            V2.car_save_profiles(true)
            V2.esc_reset()
            if ap_steer_bias_active then
                set_steer_bias(old_car, 0.0)
            end
            if ap_blinker ~= 0 then
                set_ap_blinker(old_car, 0)
            end
            if state.powered then
                try_call("VEHICLE::SET_VEHICLE_CHEAT_POWER_INCREASE", "h,f32->", old_car, 1.0)
            end
            if state.auto ~= 0 then
                try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", old_car, false)
                try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", old_car, false)
            end
        end
        state.car = veh
        V2.car_reset_feel()
        state.powered = false
        state.at_x, state.at_y, state.at_z = nil, nil, nil
        state.kind = if veh ~= nil then kind_of(me, veh) else 0
        if veh == nil then
            reset_ap_state()
            state.auto = 0
            ui_status_id = "off"
            ui_last_dest_left_m = -1.0
        else
            local labels = {
                [0] = "vehicle: not a car, motorbike, boat, heli, or plane; left to the game",
                [1] = "vehicle: a car/quad",
                [2] = "vehicle: a motorbike",
                [3] = "vehicle: a boat/jetski",
                [4] = "vehicle: a helicopter",
                [5] = "vehicle: a plane",
            }
            vise.log("fsd: " .. (labels[state.kind] or "vehicle: unknown"))
        end
    end

    -- Autodrive: Kerosene GPS-route cruise (with road-node fallback, stuck reverse, lost-way recovery, and boats).
    if ask ~= nil or state.auto ~= 0 or ap_pace_changed then
        local function pad_input_active(name: string): boolean
            if name == "" or name == "NONE" then
                return false
            end
            if name == "LT" or name == "RT" then
                return pad_axis(name) > 0.3
            end
            return pad_down(name)
        end
        local kb_brake = (not ui_panel_open) and cfg.kb_cancel_brake_vk > 0 and (vise.input ~= nil and vise.input.is_key_down ~= nil and (function()
            local ok, d = pcall(vise.input.is_key_down, cfg.kb_cancel_brake_vk)
            return ok and d == true
        end)())
        local kb_gas = (not ui_panel_open) and cfg.kb_cancel_gas_vk > 0 and (vise.input ~= nil and vise.input.is_key_down ~= nil and (function()
            local ok, d = pcall(vise.input.is_key_down, cfg.kb_cancel_gas_vk)
            return ok and d == true
        end)())
        local braking = ((not ui_panel_open) and pad_input_active(cfg.pad_cancel_brake)) or kb_brake
        local accelerating = ((not ui_panel_open) and pad_input_active(cfg.pad_cancel_gas)) or kb_gas
        local ok_wp, wp_active = try_call("MAP::IS_WAYPOINT_ACTIVE", "->b")
        local has_dest = (ok_wp and wp_active == true) or has_any_gps_route() or ap_parking
        local next_mode, say = step_autodrive(state.auto, ask, veh ~= nil, braking or accelerating, has_dest)
        local mode_switched = ap_pace_changed and next_mode == 2 and not ap_parking
        ap_pace_changed = false
        local st_any: any = state

        -- Block unsupported vehicles (bicycles, trains, unknown) from starting FSD.
        if veh ~= nil and next_mode ~= 0 and state.kind == 0 then
            next_mode = 0
            say = "Autodrive: unsupported vehicle"
        end

        if veh ~= nil and next_mode ~= 0 and (next_mode ~= state.auto or fresh) then
            if next_mode == 2 then
                local ok_wc, wx, wy, wz, dest_slot, dest_src = get_destination_coords(veh)
                if ok_wc and is_finite(wx) and is_finite(wy) and is_finite(wz) then
                    local ok_pos, cx, cy, cz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                    local car_x = if ok_pos and is_finite(cx) then cx else wx
                    local car_y = if ok_pos and is_finite(cy) then cy else wy
                    local car_z = if ok_pos and is_finite(cz) then cz else wz
                    if state.kind == 5 and V2.height_agl(veh, car_z, car_x, car_y) < V2.PLANE_MIN_AIRBORNE_M then
                        next_mode = 0
                        say = "Take off first, then start auto-drive"
                    else
                        local dx, dy, dz = wx, wy, wz
                        local boat_missing_water = false
                        if state.kind == 1 or state.kind == 2 then
                            dx, dy, dz = snap_to_road(wx, wy, wz, car_z)
                        elseif state.kind == 3 then
                            local ok_w, sx, sy, sz = V2.water_near(wx, wy, car_z)
                            if ok_w then
                                dx, dy, dz = sx, sy, sz
                            else
                                dz = car_z
                                boat_missing_water = true
                            end
                        else
                            local ok_hz, gz = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", wx, wy)
                            if ok_hz and is_finite(gz) and gz > -200.0 and gz < 3000.0 then
                                dz = gz
                            end
                        end
                        ap_wp_x, ap_wp_y, ap_wp_z = wx, wy, wz
                        ap_dest_x, ap_dest_y, ap_dest_z = dx, dy, dz
                        ap_gps_slot = dest_slot
                        ap_parking = false
                        ap_park_force_stop = false
                        st_any.air_landing = false
                        st_any.boat_find_water = boat_missing_water
                        reset_ap_tracking(car_x, car_y, wx, wy, dx, dy)
                        local want_gps = (state.kind == 1 or state.kind == 2) and has_any_gps_route()
                        local ok_task = give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, want_gps, dest_src)
                        if ok_task then
                            st_any.gps_pending_since_ms = -1.0
                            ap_check_at = now_ms + 1000.0
                            if say ~= nil then
                                say = "Autodrive: " .. V2.mode_label(state.kind, ap_speed_mode) .. " (brake to take over)"
                            end
                        elseif want_gps == false and state.kind >= 4 then
                            reset_ap_state()
                            next_mode = 0
                            say = "Autodrive: air autopilot unavailable on this build"
                        elseif gps_event_fresh() and st_any.gps.pending == true then
                            -- Slot 0 still computing: hold brief pending retry (up to 1.5 s) instead of getting stuck.
                            st_any.gps_pending_since_ms = now_ms
                            say = "Autodrive: waiting for GPS route"
                        else
                            reset_ap_state()
                            next_mode = 0
                            say = "Autodrive: GPS route unavailable"
                        end
                    end
                else
                    next_mode = 0
                    say = "Autodrive: could not read waypoint coords"
                end
            else
                local pace = AP_MODE_SPEEDS[ap_speed_mode]
                try_call("TASK::TASK_VEHICLE_DRIVE_WANDER", "h,h,f32,i32,b->", me, veh, pace, CRUISE_STYLE, false)
                try_call("TASK::SET_DRIVE_TASK_CRUISE_SPEED", "h,f32->", me, pace)
            end
        elseif veh ~= nil and mode_switched then
            -- Replace the active vehicle autopilot mission directly (skip CLEAR_PED_TASKS so task_active stays true).
            reset_ap_state()
            set_ap_blinker(veh, 0)
            local ok_wc, wx, wy, wz, dest_slot, dest_src = get_destination_coords(veh)
            if ok_wc and is_finite(wx) and is_finite(wy) and is_finite(wz) then
                local ok_pos, cx, cy, cz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                local car_x = if ok_pos and is_finite(cx) then cx else wx
                local car_y = if ok_pos and is_finite(cy) then cy else wy
                local car_z = if ok_pos and is_finite(cz) then cz else wz
                local dx, dy, dz = wx, wy, wz
                local boat_missing_water = false
                if state.kind == 1 or state.kind == 2 then
                    dx, dy, dz = snap_to_road(wx, wy, wz, car_z)
                elseif state.kind == 3 then
                    local ok_w, sx, sy, sz = V2.water_near(wx, wy, car_z)
                    if ok_w then
                        dx, dy, dz = sx, sy, sz
                    else
                        dz = car_z
                        boat_missing_water = true
                    end
                else
                    local ok_hz, gz = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", wx, wy)
                    if ok_hz and is_finite(gz) and gz > -200.0 and gz < 3000.0 then
                        dz = gz
                    end
                end
                ap_wp_x, ap_wp_y, ap_wp_z = wx, wy, wz
                ap_dest_x, ap_dest_y, ap_dest_z = dx, dy, dz
                ap_gps_slot = dest_slot
                ap_parking = false
                ap_park_force_stop = false
                st_any.air_landing = false
                st_any.boat_find_water = boat_missing_water
                reset_ap_tracking(car_x, car_y, wx, wy, dx, dy)
                local want_gps = (state.kind == 1 or state.kind == 2) and has_any_gps_route()
                local ok_task = give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, want_gps, dest_src)
                if ok_task then
                    ap_check_at = now_ms + 1000.0
                    vise.log("fsd: mode switch restart -> " .. V2.mode_label(state.kind, ap_speed_mode))
                elseif gps_event_fresh() and st_any.gps.pending == true then
                    st_any.gps_pending_since_ms = now_ms
                else
                    reset_ap_state()
                    next_mode = 0
                end
            else
                reset_ap_state()
                next_mode = 0
            end
        elseif next_mode == 0 and state.auto ~= 0 and veh ~= nil then
            reset_ap_state()
            set_ap_blinker(veh, 0)
            try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
            try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
        end

        -- Pending Slot 0 grace retry (resolves brief pending route right after placing a waypoint).
        if next_mode == 2 and veh ~= nil and st_any.gps_pending_since_ms >= 0.0 and not ap_using_gps and (state.kind == 1 or state.kind == 2) then
            if has_any_gps_route() and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
                local ok_retry = give_drive_task(me, veh, ap_dest_x, ap_dest_y, ap_dest_z, ap_speed_mode, true, "pending_ready")
                if ok_retry then
                    st_any.gps_pending_since_ms = -1.0
                    ap_check_at = now_ms + 1000.0
                end
            elseif (now_ms - st_any.gps_pending_since_ms) >= 1500.0 then
                reset_ap_state()
                next_mode = 0
                say = "Autodrive: GPS route unavailable"
            end
        end

        -- Periodic checks while driving: retarget moved waypoint, arrival/parking, stuck/lost-way recovery, slow zone.
        if next_mode == 2 and veh ~= nil and not ap_parking and now_ms >= ap_check_next_ms then
            ap_check_next_ms = now_ms + AP_CHECK_INTERVAL_MS
            local ok_s, spd_r = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
            local spd = if ok_s and is_finite(spd_r) then spd_r else 0.0

            do
                local ok_pos, px, py, pz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                if ok_pos and is_finite(px) and is_finite(py) and is_finite(pz) then
                    local ok_d, wx, wy, wz, dest_slot, dest_src = get_destination_coords(veh)
                    if ok_d and is_finite(wx) and is_finite(wy) and is_finite(wz) then
                        if ap_wp_x ~= nil and ap_wp_y ~= nil and flat_dist(wx, wy, ap_wp_x, ap_wp_y) > AP_RETARGET_DIST then
                            if V2.esc.phase ~= "idle" then set_steer_bias(veh, 0.0); V2.esc_reset() end
                            stop_corner_push(me, veh, nil)
                            stop_overtake(me, veh, nil)
                            local dx, dy, dz = wx, wy, wz
                            local boat_missing_water = false
                            if state.kind == 1 or state.kind == 2 then
                                dx, dy, dz = snap_to_road(wx, wy, wz, pz)
                            elseif state.kind == 3 then
                                local ok_w, sx, sy, sz = V2.water_near(wx, wy, pz)
                                if ok_w then
                                    dx, dy, dz = sx, sy, sz
                                else
                                    dz = pz
                                    boat_missing_water = true
                                end
                            else
                                local ok_hz, gz = try_call("PATH::GET_APPROX_HEIGHT_FOR_POINT", "f32,f32->f32", wx, wy)
                                if ok_hz and is_finite(gz) and gz > -200.0 and gz < 3000.0 then
                                    dz = gz
                                end
                            end
                            ap_wp_x, ap_wp_y, ap_wp_z = wx, wy, wz
                            ap_dest_x, ap_dest_y, ap_dest_z = dx, dy, dz
                            ap_gps_slot = dest_slot
                            st_any.air_landing = false
                            st_any.boat_find_water = boat_missing_water
                            reset_ap_tracking(px, py, wx, wy, dx, dy)
                            local want_gps = (state.kind == 1 or state.kind == 2) and has_any_gps_route()
                            give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, want_gps, dest_src)
                            notify("Autodrive: new destination", 1800)
                        end
                    end

                    if ap_wp_x ~= nil and ap_wp_y ~= nil and ap_wp_z ~= nil then
                        local left, z_ok = remaining_route_dist(px, py, pz)
                        if state.kind >= 3 then
                            local tx = ap_dest_x or ap_wp_x
                            local ty = ap_dest_y or ap_wp_y
                            left = flat_dist(px, py, tx, ty)
                            z_ok = true
                        end

                        -- Boat retry openWater/waterNear once closer than 900 m (distant water may not be loaded initially).
                        if state.kind == 3 and st_any.boat_find_water and left < V2.WATER_FIND_DIST then
                            local ok_w, sx, sy, sz = V2.water_near(ap_wp_x, ap_wp_y, pz)
                            if ok_w then
                                st_any.boat_find_water = false
                                ap_dest_x, ap_dest_y, ap_dest_z = sx, sy, sz
                                give_drive_task(me, veh, sx, sy, sz, ap_speed_mode, false, "water_snap")
                            elseif missing["WATER::GET_WATER_HEIGHT_NO_WAVES"] then
                                st_any.boat_find_water = false
                            end
                        end

                        -- Boats: stop smoothly on arrival (no car parking mission=5).
                        if state.kind == 3 and left <= AP_BOAT_ARRIVE_DIST then
                            stop_corner_push(me, veh, nil)
                            stop_overtake(me, veh, nil)
                            ap_parking = true
                            ap_park_started_at = now_ms
                            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                            vise.log(string.format("fsd: Autodrive: boat stopping (%.0f m)", left))
                        -- Helicopters: descend cleanly via MISSION_GOTO (4) to ~40 m AGL, then hand controls back.
                        -- (MISSION_LAND = 20 loops at 16-24 m AGL on both open ground and helipads in 1.0.2.1.)
                        elseif state.kind == 4 and left <= V2.HELI_ARRIVE_DIST then
                            local lx = ap_dest_x or ap_wp_x
                            local ly = ap_dest_y or ap_wp_y
                            local lz = ap_dest_z or ap_wp_z
                            local ok_cp, cpx, cpy, cpz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                            local cur_agl = if ok_cp and is_finite(cpz) then V2.height_agl(veh, cpz, cpx, cpy) else 50.0
                            if cur_agl <= 40.0 then
                                reset_ap_state()
                                try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                                next_mode = 0
                                say = if cfg.language == "es" then "En destino — aterriza tú" else "At destination — land manually"
                                vise.log(string.format("fsd: Autodrive: heli arrived hover handoff (dist=%.0fm agl=%.1fm)", left, cur_agl))
                            else
                                ap_parking = true
                                st_any.air_landing = true
                                st_any.air_land_started_ms = now_ms
                                local ok_ld = try_call(
                                    "TASK::TASK_HELI_MISSION",
                                    "h,h,h,h,v3,i32,f32,f32,f32,i32,f32,i32,v3,v3->",
                                    me,
                                    veh,
                                    ZERO_HANDLE,
                                    ZERO_HANDLE,
                                    lx,
                                    ly,
                                    lz + 35.0,
                                    V2.MISSION_GOTO,
                                    12.0,
                                    20.0,
                                    -1.0,
                                    0,
                                    0.0,
                                    0,
                                    0.0,
                                    0.0,
                                    0.0,
                                    0.0,
                                    0.0,
                                    0.0
                                )
                                if ok_ld then
                                    vise.log(string.format("fsd: Autodrive: heli descend (dist=%.0fm agl=%.1fm)", left, cur_agl))
                                    notify(if cfg.language == "es" then "Descendiendo al destino" else "Descending to destination", 2200)
                                else
                                    reset_ap_state()
                                    try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                                    next_mode = 0
                                    say = if cfg.language == "es" then "En destino — aterriza tú" else "At destination — land manually"
                                end
                            end
                        -- Planes: hand controls back cleanly on arrival (250 m radius).
                        elseif state.kind == 5 and left <= V2.PLANE_ARRIVE_DIST then
                            reset_ap_state()
                            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                            next_mode = 0
                            say = if cfg.language == "es" then "Has llegado: toma los controles" else "You're there: take the controls"
                            vise.log(string.format("fsd: Autodrive: plane arrived (%.0f m)", left))
                        elseif (state.kind == 1 or state.kind == 2) and left <= PARK_TRIGGER_DIST and z_ok then
                            stop_corner_push(me, veh, nil)
                            stop_overtake(me, veh, nil)
                            rt.ap_near_stop_since_ms = -1.0
                            ap_parking = true
                            ap_park_force_stop = false
                            ap_using_gps = false
                            set_ap_blinker(veh, 0)
                            ap_check_at = now_ms + 1000.0
                            try_call("VEHICLE::_ALLOW_AUTOPILOT_FOR_VEHICLE", "h,b->", veh, true)
                            local ok_pk = try_call(
                                "TASK::_TASK_VEHICLE_AUTOPILOT_TO_COORD",
                                "h,i32,v3,f32,u64->",
                                veh,
                                PARK_MISSION,
                                ap_wp_x,
                                ap_wp_y,
                                ap_wp_z,
                                PARK_SPEED,
                                PARK_STYLE
                            )
                            try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, true)
                            if ok_pk then
                                ap_park_started_at = now_ms
                                vise.log(string.format("fsd: Autodrive: parking (%.0f m)", left))
                            else
                                vise.log("fsd: park handoff failed")
                            end
                        elseif (state.kind == 1 or state.kind == 2) and left <= 55.0 and z_ok and spd < 0.8 and not radar_car_ahead(14.0) then
                            if rt.ap_near_stop_since_ms < 0.0 then
                                rt.ap_near_stop_since_ms = now_ms
                            elseif (now_ms - rt.ap_near_stop_since_ms) >= 12000.0 then
                                reset_ap_state()
                                set_ap_blinker(veh, 0)
                                try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
                                try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                                try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                                next_mode = 0
                                vise.log(string.format("fsd: Autodrive: arrived (stopped near dest, %.0f m)", left))
                            end
                        else
                            rt.ap_near_stop_since_ms = -1.0
                            -- Un-latch slow zone if true remaining route grows past 100 m (e.g. overpass/detour).
                            if (state.kind == 1 or state.kind == 2) then
                                if ap_slow_zone and left > 100.0 then
                                    ap_slow_zone = false
                                    if ap_using_gps and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
                                        local want_pace = ap_live_pace(veh, ap_speed_mode)
                                        issue_autopilot_to_coord(veh, ap_dest_x, ap_dest_y, ap_dest_z, want_pace, ap_base_gps_style(ap_speed_mode), AP_MODE_NO_LIMIT[ap_speed_mode])
                                        rt.ap_last_cruise_pace = want_pace
                                        rt.ap_cruise_sync_at_ms = now_ms + 2000.0
                                    end
                                elseif not ap_slow_zone and left < AP_SLOW_ZONE_DIST and z_ok and AP_MODE_SPEEDS[ap_speed_mode] > AP_SLOW_ZONE_SPEED then
                                    ap_slow_zone = true
                                    if ap_using_gps and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
                                        issue_autopilot_to_coord(veh, ap_dest_x, ap_dest_y, ap_dest_z, AP_SLOW_ZONE_SPEED, ap_base_gps_style(ap_speed_mode), AP_MODE_NO_LIMIT[ap_speed_mode])
                                        rt.ap_last_cruise_pace = AP_SLOW_ZONE_SPEED
                                        rt.ap_cruise_sync_at_ms = now_ms + 2000.0
                                    end
                                end
                            end

                            -- Differentiated stuck.Watch (adapted from ADU stuck.h, MIT):
                            --   * Ground (1/2): kCalm (mode 1-2) / kFastest (mode 3-4), heading-turn grace + Waits/Idles/Tries + kPatience=90s.
                            --     3s stop refresh (120s cap) remains untouched for red lights/queues!
                            --   * Boat/Heli/Plane (3/4/5): kSlow (25/25/50/75/125s).
                            if ap_using_gps then
                                local hdg_rad = math.rad(V2.heading_deg(veh))
                                if state.kind >= 3 then
                                    local act = V2.stuck_look(px, py, hdg_rad, spd, "tries", false, V2.STUCK_SLOW)
                                    if (act == "again" or act == "backup") and now_ms >= st_any.stuck_reissue_cd_ms then
                                        st_any.stuck_reissue_cd_ms = now_ms + 12000.0
                                        local dx = ap_dest_x or ap_wp_x
                                        local dy = ap_dest_y or ap_wp_y
                                        local dz = ap_dest_z or ap_wp_z
                                        give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, false, "stuck_slow_reissue")
                                    elseif act == "giveup" then
                                        reset_ap_state()
                                        try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                                        next_mode = 0
                                        say = if cfg.language == "es" then "Toma el control: atascado" else "Take over: auto-drive stuck"
                                    end
                                else
                                    if V2.esc.phase == "idle" and now_ms >= V2.esc.resume_boost_until_ms then
                                        local ok_tl_s, at_tl_s = try_call("VEHICLE::IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS", "h->b", veh)
                                        local waits = (ok_tl_s and at_tl_s == true) or radar_car_ahead(14.0)
                                        local driver_kind = if waits then "waits" elseif (ap_speed_mode <= 2 and spd < 0.8) then "idles" else "tries"
                                        local calm = (ap_speed_mode <= 2)
                                        local times = if calm then V2.STUCK_CALM else V2.STUCK_FASTEST
                                        local act = V2.stuck_look(px, py, hdg_rad, spd, driver_kind, calm, times)
                                        if (act == "again" or act == "backup") and not waits and spd < 1.5 and now_ms >= st_any.stuck_reissue_cd_ms then
                                            st_any.stuck_reissue_cd_ms = now_ms + 8000.0
                                            stop_corner_push(me, veh, nil)
                                            stop_overtake(me, veh, nil)
                                            local dx = ap_dest_x or ap_wp_x
                                            local dy = ap_dest_y or ap_wp_y
                                            local dz = ap_dest_z or ap_wp_z
                                            if has_any_gps_route() then
                                                give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, true, "stuck_" .. act)
                                                vise.log("fsd: stuck.Watch -> " .. act .. " re-issue gps_cruise")
                                            end
                                        elseif act == "giveup" and not waits and spd < 1.5 and now_ms >= st_any.stuck_reissue_cd_ms then
                                            -- Re-issue cleanly without prematurely killing long traffic waits (120s stop refresh governs red lights).
                                            st_any.stuck_reissue_cd_ms = now_ms + 12000.0
                                            stop_corner_push(me, veh, nil)
                                            stop_overtake(me, veh, nil)
                                            local dx = ap_dest_x or ap_wp_x
                                            local dy = ap_dest_y or ap_wp_y
                                            local dz = ap_dest_z or ap_wp_z
                                            if has_any_gps_route() then
                                                give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, true, "stuck_giveup_retry")
                                                vise.log("fsd: stuck.Watch -> giveup threshold reached (re-issued)")
                                            end
                                        end
                                    end
                                end
                            end

                            -- Lost-way recovery while following GPS route: re-issue normal GPS cruise instead of fallback.
                            if (state.kind == 1 or state.kind == 2) and ap_using_gps and lost_way(left, spd) then
                                stop_corner_push(me, veh, nil)
                                stop_overtake(me, veh, nil)
                                local dx = ap_dest_x or ap_wp_x
                                local dy = ap_dest_y or ap_wp_y
                                local dz = ap_dest_z or ap_wp_z
                                reset_ap_tracking(px, py, ap_wp_x, ap_wp_y, dx, dy)
                                if has_any_gps_route() then
                                    give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, true, "lost_way_reissue")
                                    vise.log("fsd: lost way -> re-issued gps_cruise")
                                else
                                    vise.log("fsd: lost way -> no GPS route active")
                                end
                            end
                        end
                    end
                end
            end
        elseif next_mode == 2 and veh ~= nil and ap_parking then
            -- Auto-disable once the vehicle has come to a stop / landed at the destination.
            local elapsed_park = now_ms - (if state.kind == 4 and st_any.air_landing then st_any.air_land_started_ms else ap_park_started_at)
            if state.kind == 4 and st_any.air_landing then
                local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
                local cur_spd = if ok_s and is_finite(spd) then spd else 0.0
                local ok_pp, ppx, ppy, ppz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                local agl = if ok_pp and is_finite(ppz) then V2.height_agl(veh, ppz, ppx, ppy) else 999.0
                if agl <= 40.0 or elapsed_park >= V2.HELI_LAND_TIMEOUT_MS then
                    reset_ap_state()
                    try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    next_mode = 0
                    say = if cfg.language == "es" then "En destino — aterriza tú" else "At destination — land manually"
                    vise.log(string.format("fsd: Autodrive: heli descend_done agl=%.1fm spd=%.1f %.1fs", agl, cur_spd, elapsed_park / 1000.0))
                end
            elseif state.kind == 3 then
                local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
                local cur_spd = if ok_s and is_finite(spd) then spd else 0.0
                if cur_spd < 1.0 or elapsed_park >= 4000.0 then
                    try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                    next_mode = 0
                    vise.log("fsd: Autodrive: arrived")
                    reset_ap_state()
                else
                    try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, math.max(0.0, cur_spd - 8.0 * dt), false)
                end
            else
                local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
                local cur_spd = if ok_s and is_finite(spd) then spd else 0.0
                local park_dist = 0.0
                local tgt_x = ap_wp_x or ap_dest_x
                local tgt_y = ap_wp_y or ap_dest_y
                if tgt_x ~= nil and tgt_y ~= nil then
                    local ok_pp, ppx, ppy, _ppz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                    if ok_pp and is_finite(ppx) and is_finite(ppy) then
                        park_dist = flat_dist(ppx, ppy, tgt_x, tgt_y)
                    end
                end

                -- Safety cap: never let native parking wander > 35 m away or > 10 s searching for another curb.
                if not ap_park_force_stop and (elapsed_park >= 10000.0 or (elapsed_park >= 2500.0 and park_dist > 35.0)) then
                    ap_park_force_stop = true
                    try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                    try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    vise.log(string.format(
                        "fsd: parking cap reached (%.0fm, %.1fs), stopping smoothly",
                        park_dist,
                        elapsed_park / 1000.0
                    ))
                end

                if ap_park_force_stop then
                    if cur_spd <= 0.6 or elapsed_park >= 14000.0 then
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                        next_mode = 0
                        vise.log("fsd: Autodrive: arrived")
                        reset_ap_state()
                        set_ap_blinker(veh, 0)
                        try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
                        try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                        try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    else
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, math.max(0.0, cur_spd - 5.5 * dt), false)
                    end
                elseif elapsed_park >= 2500.0 then
                    local ok_act, ap_active = try_call("TASK::_TASK_VEHICLE_IS_AUTOPILOT_ACTIVE", "h->b", veh)
                    local stopped = ok_s and is_finite(spd) and spd <= 0.6
                    local task_done = ok_act and ap_active == false
                    if stopped or task_done then
                        next_mode = 0
                        vise.log("fsd: Autodrive: arrived")
                        reset_ap_state()
                        set_ap_blinker(veh, 0)
                        try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
                        try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
                        try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
                    end
                end
            end
        end

        if next_mode == 2 and veh ~= nil and ap_check_at > 0.0 and now_ms >= ap_check_at then
            ap_check_at = 0.0
            local ok_act, ap_active = try_call("TASK::_TASK_VEHICLE_IS_AUTOPILOT_ACTIVE", "h->b", veh)
            local ok_st, ap_state = try_call("TASK::_GET_CAR_AUTOPILOT_STATE", "h->i32", veh)
            local ok_va, veh_ap = try_call("VEHICLE::_GET_AUTOPILOT_ACTIVE", "h->b", veh)
            local ok_s, spd = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
            local ok_l, lim = try_call("VEHICLE::_GET_SEGMENT_SPEED_LIMIT_FOR_VEHICLE", "h,b->f32", veh, false)
            vise.log(string.format(
                "fsd: autopilot +1s check: gps=%s task_active=%s state=%s veh_flag=%s speed=%.1fkm/h limit=%.1fkm/h kind=%d",
                tostring(ap_using_gps),
                if ok_act then tostring(ap_active) else "n/a",
                if ok_st then tostring(ap_state) else "n/a",
                if ok_va then tostring(veh_ap) else "n/a",
                if ok_s and is_finite(spd) then spd * 3.6 else -1.0,
                if ok_l and is_finite(lim) then lim * 3.6 else -1.0,
                state.kind
            ))
        end

        -- Exit cinematic camera once when Autodrive starts (never fight GTA's idle cinematic camera every tick).
        if state.auto == 0 and next_mode ~= 0 then
            local ok_cin, is_cin = try_call("CAMERA::IS_CINEMATIC_CAM_RENDERING", "->b")
            if ok_cin and is_cin == true then
                try_call("CAMERA::_TRIGGER_CINEMATIC_CAM_EXIT", "->")
            end
        end

        state.auto = next_mode
        ask = nil
        if say ~= nil then
            notify(say)
        end
    end

    if veh == nil then
        return
    end

    local ok_spd, speed_raw = try_call("ENTITY::GET_ENTITY_SPEED", "h->f32", veh)
    local speed = if ok_spd and is_finite(speed_raw) then speed_raw else 0.0

local function update_race_oncoming_guard(veh: string, _wheel_speed: number)
    local st: any = state
    local is_on = st.race_onc_on == true
    local base_style = ap_base_gps_style(ap_speed_mode)
    local dx = ap_dest_x or ap_wp_x
    local dy = ap_dest_y or ap_wp_y
    local dz = ap_dest_z or ap_wp_z

    local function set_onc(on_flag: boolean, reason: string, ad_v: number?, as_v: number?, my_v: number?)
        if on_flag == (st.race_onc_on == true) then
            return
        end
        if dx == nil or dy == nil or dz == nil then
            st.race_onc_on = false
            return
        end
        -- Clear 0x1 (wait behind), keep 0x4 (avoid cars), enable 0x40000 (overtake) + 0x200 (oncoming lane) -> 0x14923E.
        local want_style = if on_flag then bit32.bor(bit32.band(base_style, bit32.bnot(0x1)), 0x40204) else base_style
        local pace = ap_live_pace(veh, ap_speed_mode)
        issue_autopilot_to_coord(veh, dx, dy, dz, pace, want_style, AP_MODE_NO_LIMIT[ap_speed_mode])
        rt.ap_last_cruise_pace = pace
        rt.ap_cruise_sync_at_ms = now_ms + 2000.0
        st.race_onc_on = on_flag
        st.race_onc_flip_at_ms = now_ms
        if on_flag then
            st.race_onc_clear_at_ms = 0.0
            if cfg.debug_log then
                vise.log(string.format(
                    "fsd: race overtake+oncoming ON style=0x%X (ahead=%.0fm/%.0fkmh me=%.0fkmh)",
                    want_style,
                    ad_v or 0.0,
                    (as_v or 0.0) * 3.6,
                    (my_v or 0.0) * 3.6
                ))
            end
        else
            vise.log("fsd: race overtake+oncoming OFF (" .. reason .. ")")
        end
    end

    if not cfg.overtake or ap_speed_mode ~= 4 or not ap_using_gps or state.kind >= 3 or ap_parking or ap_slow_zone or not radar_fresh() or V2.esc.phase ~= "idle" or now_ms < V2.esc.resume_boost_until_ms then
        st.race_onc_blk_since_ms = 0.0
        if is_on and V2.esc.phase == "idle" and now_ms >= V2.esc.resume_boost_until_ms then
            set_onc(false, if not cfg.overtake then "disabled" elseif not radar_fresh() then "stale_radar" else "mode_guard")
        elseif is_on and V2.esc.phase ~= "idle" then
            st.race_onc_on = false
        end
        return
    end

    local my_speed = rnum("spd", 0.0)
    local ad = rgap("ag", "ad", 4.8)
    local as = rnum("as", 0.0)
    local left_ok, left_onc = lane_is_safe(1, my_speed, as, true, veh, not is_on, true)

    if is_on then
        -- Immediate off if oncoming appears; require 400 ms sustained block for side/cross flicker before aborting.
        if not left_ok then
            if left_onc then
                st.race_onc_blk_since_ms = 0.0
                set_onc(false, "oncoming")
                return
            end
            if (tonumber(st.race_onc_blk_since_ms) or 0.0) <= 0.0 then
                st.race_onc_blk_since_ms = now_ms
                return
            elseif (now_ms - st.race_onc_blk_since_ms) < 400.0 then
                return
            end
            st.race_onc_blk_since_ms = 0.0
            if cfg.debug_log then
                local lsb = rnum("lsb", 1.0)
                local lc = rnum("lc", 1.0)
                local ab = rnum("ab", 0.0)
                local lb = rnum("lb", 0.0)
                local lag = rgap("lag", "lad", 5.0)
                local las = rnum("las", -1.0)
                set_onc(false, string.format(
                    "lane_blocked lsb=%.0f lc=%.0f ab=%.0f lb=%.0f lag=%.1fm las=%.0fkmh ad=%.1fm as=%.0fkmh me=%.0fkmh",
                    lsb, lc, ab, lb, lag, las * 3.6, ad, as * 3.6, my_speed * 3.6
                ))
            else
                set_onc(false, "lane_blocked")
            end
            return
        end
        st.race_onc_blk_since_ms = 0.0
        if ad >= 40.0 then
            if (st.race_onc_clear_at_ms or 0.0) <= 0.0 then
                st.race_onc_clear_at_ms = now_ms + 1500.0
            elseif now_ms >= st.race_onc_clear_at_ms then
                st.race_onc_blk_since_ms = 0.0
                set_onc(false, "clear")
            end
        else
            st.race_onc_clear_at_ms = 0.0
        end
        return
    end

    st.race_onc_blk_since_ms = 0.0

    -- Turn 0x200 ON when approaching a slower car or waiting behind a slow/stopped car, far from a turn, and oncoming is clear.
    if (now_ms - (st.race_onc_flip_at_ms or 0.0)) < 400.0 then
        return
    end
    local near_turn_dir = detect_gps_turn(veh, my_speed)
    if near_turn_dir == 0 and ad >= 5.0 and ad < 40.0 and (as < my_speed - 2.0 or as < 5.0) and left_ok then
        set_onc(true, "clear", ad, as, my_speed)
    end
end

local function update_visual_overtake(veh: string, _wheel_speed: number)
    local st: any = state
    if not cfg.overtake or not radar_fresh() or not ap_using_gps or state.kind >= 3 or ap_parking or ap_slow_zone or ap_radar == nil or V2.esc.phase ~= "idle" then
        ap_overtake_dir = 0
        st.vis_ov_armed_until_ms = 0.0
        st.vis_ov_hold_until_ms = 0.0
        st.vis_ov_max_until_ms = 0.0
        return
    end
    local my_speed = rnum("spd", 0.0)
    if detect_gps_turn(veh, my_speed) ~= 0 then
        ap_overtake_dir = 0
        st.vis_ov_hold_until_ms = 0.0
        st.vis_ov_max_until_ms = 0.0
        return
    end
    local ad = rgap("ag", "ad", 4.8)
    local as = rnum("as", 0.0)

    if my_speed > 6.5 and ad < 38.0 and as >= 0.0 and as < my_speed - 2.0 then
        st.vis_ov_armed_until_ms = now_ms + 4000.0
    end

    local side_dir = 0
    local cars = ap_radar.cars
    if type(cars) == "table" then
        local best_fwd = 999.0
        for _, c in ipairs(cars) do
            if type(c) == "table" and #c >= 4 and (tonumber(c[4]) or 0) == 1 then
                local fwd = tonumber(c[1]) or 999.0
                local lat = tonumber(c[2]) or 0.0
                if fwd >= -2.5 and fwd <= 26.0 then
                    if lat >= 1.6 and lat <= 5.2 and fwd < best_fwd then
                        best_fwd = fwd
                        side_dir = 1
                    elseif lat <= -1.6 and lat >= -5.2 and fwd < best_fwd then
                        best_fwd = fwd
                        side_dir = -1
                    end
                end
            end
        end
    end

    if ap_overtake_dir ~= 0 then
        local timed_out = (st.vis_ov_max_until_ms or 0.0) > 0.0 and now_ms >= st.vis_ov_max_until_ms
        local min_done = now_ms >= (st.vis_ov_hold_until_ms or 0.0)
        if timed_out or (min_done and side_dir == 0 and ad >= 35.0) or my_speed < 4.0 then
            ap_overtake_dir = 0
            st.vis_ov_hold_until_ms = 0.0
            st.vis_ov_max_until_ms = 0.0
        elseif side_dir ~= 0 then
            ap_overtake_dir = side_dir
        end
        return
    end

    if side_dir ~= 0 and my_speed > 6.5 and now_ms <= (st.vis_ov_armed_until_ms or 0.0) then
        ap_overtake_dir = side_dir
        st.vis_ov_hold_until_ms = now_ms + 1200.0
        st.vis_ov_max_until_ms = now_ms + 6000.0
        if cfg.debug_log then
            vise.log(string.format("fsd: visual overtake %s", if side_dir == 1 then "left" else "right"))
        end
    end
end

    -- Pure _TASK_VEHICLE_AUTOPILOT_TO_COORD (no WANDER, keeps 1st-person hands on wheel):
    -- refresh the mission every 3.0 s while dead stopped (up to 120 s) to prevent unstuck warp at red lights/queues;
    -- after 2 minutes genuinely stuck at 0 km/h, stop refreshing so the game's native unstuck warp can free the car.
    local st_wh: any = state
    st_wh.wander_hold = false
    st_wh.wander_stop_since_ms = -1.0
    if state.auto == 2 and not ap_parking and ap_using_gps and on and (state.kind == 1 or state.kind == 2) and speed < 0.5 and V2.esc.phase == "idle" and not rt.ap_corner_push_active and now_ms >= V2.esc.resume_boost_until_ms and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
        if (st_wh.ap_stop_since_ms or -1.0) < 0.0 then
            st_wh.ap_stop_since_ms = now_ms
            st_wh.ap_cap_logged = false
        end
        if (now_ms - st_wh.ap_stop_since_ms) < 120000.0 then
            if (st_wh.ap_refresh_at_ms or 0.0) <= 0.0 then
                st_wh.ap_refresh_at_ms = now_ms + 3000.0
            elseif now_ms >= st_wh.ap_refresh_at_ms then
                st_wh.ap_refresh_at_ms = now_ms + 3000.0
                local pace = ap_live_pace(veh, ap_speed_mode)
                local refresh_style = ap_base_gps_style(ap_speed_mode)
                local onc_sent = false
                local ov_sent = false
                if cfg.overtake and (ap_speed_mode == 3 or ap_speed_mode == 4) then
                    refresh_style = bit32.bor(bit32.band(refresh_style, bit32.bnot(0x1)), 0x4000C)
                    ov_sent = true
                    if ap_speed_mode == 4 and st_wh.race_onc_on == true then
                        refresh_style = bit32.bor(refresh_style, 0x200)
                        onc_sent = true
                    end
                end
                issue_autopilot_to_coord(veh, ap_dest_x, ap_dest_y, ap_dest_z, pace, refresh_style, AP_MODE_NO_LIMIT[ap_speed_mode])
                rt.ap_last_cruise_pace = pace
                rt.ap_cruise_sync_at_ms = now_ms + 2000.0
                if cfg.debug_log and (ap_speed_mode == 3 or ap_speed_mode == 4) then
                    vise.log(string.format("fsd: stop refresh -> mode=%d overtake=%s oncoming=%s style=0x%X", ap_speed_mode, tostring(ov_sent), tostring(onc_sent), refresh_style))
                else
                    vise.log("fsd: stop refresh -> AUTOPILOT_TO_COORD")
                end
            end
        elseif not st_wh.ap_cap_logged then
            st_wh.ap_cap_logged = true
            vise.log("fsd: stop refresh cap (120s) -> allowing native unstuck")
        end
    else
        st_wh.ap_refresh_at_ms = 0.0
        st_wh.ap_stop_since_ms = -1.0
        st_wh.ap_cap_logged = false
    end

    -- Option B: cfg.overtake toggles Fast/Race passing style (0x10903E vs calm 0x109037) and Race oncoming guard (0x200).
    if state.auto == 2 and not ap_parking and on and (state.kind == 1 or state.kind == 2) then
        -- Live toggle detection (handles both direct B.cfg.overtake mutation in fsd_ui and fsd:cmd).
        if st_wh.last_overtake_cfg ~= cfg.overtake then
            st_wh.last_overtake_cfg = cfg.overtake
            if ap_using_gps and ap_speed_mode >= 3 and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
                if not cfg.overtake then
                    st_wh.race_onc_on = false
                    st_wh.race_onc_blk_since_ms = 0.0
                    st_wh.race_onc_clear_at_ms = 0.0
                end
                local want_pace = ap_live_pace(veh, ap_speed_mode)
                local want_style = ap_base_gps_style(ap_speed_mode)
                issue_autopilot_to_coord(veh, ap_dest_x, ap_dest_y, ap_dest_z, want_pace, want_style, AP_MODE_NO_LIMIT[ap_speed_mode])
                rt.ap_last_cruise_pace = want_pace
                rt.ap_cruise_sync_at_ms = now_ms + 2000.0
                if cfg.debug_log then
                    vise.log(string.format("fsd: overtake toggle -> %s style=0x%X", tostring(cfg.overtake), want_style))
                end
            end
        end
        local pushing_corner = update_corner_push(me, veh, speed)
        if not pushing_corner then
            if st_wh.wander_hold ~= true then
                if cfg.overtake then
                    update_race_oncoming_guard(veh, speed)
                elseif st_wh.race_onc_on == true then
                    update_race_oncoming_guard(veh, speed) -- safely clears 0x200 if toggled off mid-cruise
                end
            end
            update_visual_overtake(veh, speed)
        end
    else
        st_wh.last_overtake_cfg = cfg.overtake
        if ap_overtake_dir ~= 0 or ap_overtake_style_applied or rt.ap_corner_push_active or ((state :: any).race_onc_on == true) then
            (state :: any).race_onc_on = false
            stop_corner_push(me, veh, nil)
            stop_overtake(me, veh, nil)
        end
    end

    -- Automatic turn signals for Cruise / Fast / Race only (Street uses the game's own; skip boats & aircraft).
    local esc_active_man = (V2.esc.phase == "reverse" or V2.esc.phase == "pull_out" or V2.esc.phase == "merge_back")
    if cfg.blinkers and state.auto == 2 and not ap_parking and on and (state.kind == 1 or state.kind == 2) and (ap_speed_mode >= 2 or esc_active_man) then
        if esc_active_man and V2.esc.dir ~= 0 then
            local esc_blk = if V2.esc.phase == "merge_back" then -V2.esc.dir else V2.esc.dir
            if ap_blinker ~= esc_blk then
                set_ap_blinker(veh, esc_blk, if V2.esc.phase == "merge_back" then "escape_merge" else "escape")
            end
        elseif ap_overtake_dir ~= 0 then
            if ap_blinker ~= ap_overtake_dir then
                set_ap_blinker(veh, ap_overtake_dir, "overtake")
            end
        elseif ap_speed_mode >= 2 and now_ms >= ap_blinker_at then
            ap_blinker_at = now_ms + 250.0
            local want, angle_deg = detect_gps_turn(veh, speed)
            if want ~= ap_blinker then
                if want ~= 0 or now_ms >= ap_blinker_hold_until then
                    set_ap_blinker(veh, want, string.format("%.0f deg", angle_deg))
                end
            end
        end
    elseif ap_blinker ~= 0 then
        set_ap_blinker(veh, 0)
    end

    -- Speed limit hold on part throttle; floored (>= 0.9) is free.
    -- Autodrive modes adapt dynamically to each road's live speed limit:
    --   Street = exact limit, Cruise = +25%, Fast = +55%, Race = unlimited (skip boats).
    local share = 1.0
    local is_land = (state.kind == 1 or state.kind == 2)
    local ap_cap: number? = nil
    if state.auto == 2 and not ap_parking and on and is_land then
        ap_cap = ap_road_cap_for(veh, ap_speed_mode)
        if ap_cap ~= nil then
            -- Eased ramp-down (ADU kEase=3.5 m/s2, 2.5s) on sudden road limit drops so deceleration feels smooth.
            if st_wh.prev_road_cap > 1.0 and ap_cap < st_wh.prev_road_cap - 4.0 then
                st_wh.ease_drop_until_ms = now_ms + V2.EASE_FOR_MS
            end
            st_wh.prev_road_cap = ap_cap
            -- Gentle power taper (never hard-chops throttle at the ceiling -> no exhaust backfire spasms).
            share = clamp((ap_cap + 1.0 - speed) / 6.0, 0.25, 1.0)
        end
        -- Expire post-escape resume boost cleanly once rolling past obstacle or timer elapses.
        if V2.esc.resume_boost_until_ms > 0.0 and V2.esc.phase == "idle" then
            local boost_done = now_ms >= V2.esc.resume_boost_until_ms
                or ((not V2.esc.resume_boost_onc) and speed >= 5.5 and not radar_car_ahead(14.0))
            if boost_done then
                V2.esc.resume_boost_until_ms = 0.0
                V2.esc.resume_boost_onc = false
                if ap_using_gps and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
                    local want_pace = ap_live_pace(veh, ap_speed_mode)
                    issue_autopilot_to_coord(veh, ap_dest_x, ap_dest_y, ap_dest_z, want_pace, ap_base_gps_style(ap_speed_mode), AP_MODE_NO_LIMIT[ap_speed_mode])
                    rt.ap_last_cruise_pace = want_pace
                    rt.ap_cruise_sync_at_ms = now_ms + 2000.0
                end
            end
        end
        -- Sync vehicle autopilot pace only on meaningful road-limit shifts (>= 3 m/s, 2 s cooldown).
        if ap_using_gps and not ap_slow_zone and not ap_overtake_took_task and ((state :: any).race_onc_on ~= true)
            and ((state :: any).wander_hold ~= true)
            and V2.esc.phase == "idle" and now_ms >= V2.esc.resume_boost_until_ms
            and now_ms >= rt.ap_cruise_sync_at_ms
            and ap_dest_x ~= nil and ap_dest_y ~= nil and ap_dest_z ~= nil then
            rt.ap_cruise_sync_at_ms = now_ms + 2000.0
            local want_pace = ap_live_pace(veh, ap_speed_mode)
            if rt.ap_last_cruise_pace < 0.0 or math.abs(want_pace - rt.ap_last_cruise_pace) >= 3.0 then
                issue_autopilot_to_coord(veh, ap_dest_x, ap_dest_y, ap_dest_z, want_pace, ap_base_gps_style(ap_speed_mode), AP_MODE_NO_LIMIT[ap_speed_mode])
                rt.ap_last_cruise_pace = want_pace
            end
        end
    end

    -- Closed-loop lane-change escape when stuck behind a stopped/parked vehicle (1000-scenario verified).
    local esc = V2.esc
    if state.auto == 2 and not ap_parking and on and is_land then
        local function esc_finish(reason: string, done_ok: boolean, was_oncoming_unmerged: boolean?)
            if not done_ok then
                try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
            end
            set_steer_bias(veh, 0.0)
            if ap_blinker ~= 0 then set_ap_blinker(veh, 0) end
            local was_dir = esc.dir
            esc.phase = "idle"; esc.dir = 0; esc.is_oncoming = false; esc.still_ms = 0.0; esc.paused_abort = false
            share = 1.0
            if done_ok then esc.tries = 0; esc.cd_until_ms = now_ms + 6000.0
            else esc.cd_until_ms = now_ms + 9000.0 end
            local ok_fc, fcx, fcy = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
            if ok_fc and is_finite(fcx) and is_finite(fcy) then
                V2.stuck_reset(fcx, fcy, math.rad(V2.heading_deg(veh)), false)
            end
            st_wh.ap_stop_since_ms = -1.0; st_wh.ap_refresh_at_ms = 0.0; st_wh.stuck_reissue_cd_ms = now_ms + 4000.0
            local dx, dy, dz = ap_dest_x or ap_wp_x, ap_dest_y or ap_wp_y, ap_dest_z or ap_wp_z
            if has_any_gps_route() and dx ~= nil and dy ~= nil and dz ~= nil then
                if done_ok and ((not cfg.overtake) or (was_oncoming_unmerged == true)) then
                    local boost_s = bit32.bor(bit32.band(ap_base_gps_style(ap_speed_mode), bit32.bnot(0x1)), 0x40004)
                    if was_oncoming_unmerged == true then boost_s = bit32.bor(boost_s, 0x200) end
                    local pace = ap_live_pace(veh, ap_speed_mode)
                    apply_driver_stats(me, ap_speed_mode)
                    issue_autopilot_to_coord(veh, dx, dy, dz, pace, boost_s, AP_MODE_NO_LIMIT[ap_speed_mode])
                    rt.ap_last_cruise_pace = pace; rt.ap_cruise_sync_at_ms = now_ms + 2500.0; ap_using_gps = true
                    esc.resume_boost_until_ms = now_ms + (if was_oncoming_unmerged == true then 3500.0 else 2500.0)
                    esc.resume_boost_onc = (was_oncoming_unmerged == true)
                    vise.log(string.format("fsd: autopilot_cruise -> (%.1f, %.1f, %.1f) src=escape_boost mode=%s pace=%.1f style=0x%016X", dx, dy, dz, AP_MODE_NAMES[ap_speed_mode], pace, bit32.bor(boost_s, K_GPS_ROUTE)))
                else
                    give_drive_task(me, veh, dx, dy, dz, ap_speed_mode, true, "escape_resume")
                end
            else
                try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, true)
            end
            vise.log(string.format("fsd: escape end -> %s (dir=%s)", reason, if was_dir == 1 then "L" elseif was_dir == -1 then "R" else "0"))
        end

        local function esc_begin(dir: number, ag_now: number, is_tl_now: boolean, lat_mag: number, is_onc_lane: boolean)
            local ok_b, cx, cy, _cz, rfx, rfy, _rrx, _rry, _pitch, has_gps_tan = V2.esc_road_basis(veh)
            if not ok_b then esc.phase = "idle"; esc.cd_until_ms = now_ms + 8000.0; return end
            local ml_now, mw_now = rnum("ml", 4.8), rnum("mw", 2.0)
            local al_now, aw_now = rnum("al", 4.8), rnum("aw", 2.0)
            local swing_base = if has_gps_tan then 3.6 else 4.3
            local swing_clear = clamp(swing_base + 0.40 * math.max(0.0, ml_now - 4.2) + 0.50 * math.max(0.0, mw_now + aw_now - 3.8), if has_gps_tan then 3.8 else 4.5, 5.8)
            local need_rev = ag_now < swing_clear
            local rev_need = if need_rev then clamp(swing_clear - ag_now + 0.4, 1.5, 3.2) else 0.0
            if need_rev then
                local bg_now = if radar_fresh() then rgap("bg", "bd", 4.8) else 999.0
                local rear_ok, rear_why = V2.esc_rear_clear(veh, rev_need + 0.8)
                if not rear_ok then
                    local squeezed = false
                    if rear_why ~= "rear_wall" and bg_now < 50.0 then
                        local avail_rev = clamp(bg_now - 0.9, 0.0, rev_need)
                        if avail_rev >= 1.3 and (ag_now + avail_rev) >= (swing_clear - 0.3) and select(1, V2.esc_rear_clear(veh, avail_rev + 0.5)) then
                            rev_need = avail_rev
                            squeezed = true
                        end
                    end
                    if not squeezed then
                        if esc.phase ~= "wait_clear" then
                            esc.phase = "wait_clear"; esc.wait_started_ms = now_ms; esc.wait_check_at_ms = now_ms + 250.0
                            vise.log(string.format("fsd: escape waiting rear clear (dir=%s ag=%.1fm need_rev=%.1fm why=%s)", if dir == 1 then "L" else "R", ag_now, rev_need, rear_why))
                        end
                        return
                    end
                end
            end
            esc.dir = dir; esc.is_oncoming = is_onc_lane; esc.target_lat = lat_mag
            esc.ox, esc.oy = cx, cy; esc.fx, esc.fy = rfx, rfy; esc.start_hdg = math.atan2(rfy, rfx)
            esc.ag_init = ag_now; esc.ml_init = ml_now; esc.mw_init = mw_now; esc.aw_init = aw_now; esc.rev_need = rev_need
            local obs_fwd = ag_now + (ml_now + al_now) * 0.5
            esc.obs_x, esc.obs_y = cx + rfx * obs_fwd, cy + rfy * obs_fwd
            esc.obs_clear = clamp(ml_now + ag_now + al_now + 1.5, 8.5, 28.0)
            esc.started_ms = now_ms; esc.log_at_ms = now_ms + 500.0; esc.prog_x, esc.prog_y, esc.prog_at_ms = cx, cy, now_ms
            esc.tries += 1
            stop_corner_push(me, veh, nil); stop_overtake(me, veh, nil)
            try_call("TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", veh, false)
            try_call("VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", veh, false)
            try_call("TASK::CLEAR_PED_TASKS", "h,b->", me, true)
            if need_rev then
                esc.phase = "reverse"
                vise.log(string.format("fsd: escape start -> reverse (dir=%s onc=%s lat=%.1fm ag=%.1fm rev=%.1fm clear=%.1fm mode=%d light=%s)", if dir == 1 then "L" else "R", tostring(is_onc_lane), esc.target_lat, ag_now, rev_need, esc.obs_clear, ap_speed_mode, tostring(is_tl_now)))
            else
                esc.phase = "pull_out"
                vise.log(string.format("fsd: escape start -> pull_out (dir=%s onc=%s lat=%.1fm ag=%.1fm clear=%.1fm mode=%d)", if dir == 1 then "L" else "R", tostring(is_onc_lane), esc.target_lat, ag_now, esc.obs_clear, ap_speed_mode))
            end
        end

        if esc.paused_abort and esc.phase ~= "idle" then
            esc_finish("paused", false)
        elseif speed > 5.0 and esc.phase == "idle" then
            esc.still_ms = 0.0; esc.tries = 0
        elseif esc.phase == "idle" then
            local ok_tl_e, at_tl_e = try_call("VEHICLE::IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS", "h->b", veh)
            local is_tl_e = ok_tl_e and at_tl_e == true
            local can_on_light = (ap_speed_mode >= 3) or (not is_tl_e)
            local ag_now = if radar_fresh() then rgap("ag", "ad", 4.8) else 999.0
            local blocked_close = radar_fresh() and ag_now < 12.0 and rnum("as", 99.0) < 1.5
            local wait_lim = if ap_speed_mode >= 3 then 1500.0 else 5500.0
            if speed < 0.5 and blocked_close and can_on_light and esc.tries < 2 and now_ms >= esc.cd_until_ms then
                esc.still_ms += dt * 1000.0
                if esc.still_ms >= wait_lim then
                    esc.still_ms = 0.0
                    local est_clear = clamp(rnum("ml", 4.8) + ag_now + rnum("al", 4.8) + 1.5, 8.5, 28.0)
                    local ok_l, lat_l, why_l, onc_l = V2.esc_lane_ok(veh, 1, est_clear)
                    local ok_r, lat_r, why_r, onc_r = V2.esc_lane_ok(veh, -1, est_clear)
                    if ok_l and ok_r then
                        if onc_l and not onc_r then esc_begin(-1, ag_now, is_tl_e, lat_r, onc_r)
                        elseif onc_r and not onc_l then esc_begin(1, ag_now, is_tl_e, lat_l, onc_l)
                        elseif lat_r + 0.5 < lat_l then esc_begin(-1, ag_now, is_tl_e, lat_r, onc_r)
                        else esc_begin(1, ag_now, is_tl_e, lat_l, onc_l) end
                    elseif ok_l then esc_begin(1, ag_now, is_tl_e, lat_l, onc_l)
                    elseif ok_r then esc_begin(-1, ag_now, is_tl_e, lat_r, onc_r)
                    elseif why_l == "side_car" or why_r == "side_car" or string.sub(why_l, 1, 3) == "onc" or string.sub(why_r, 1, 3) == "onc" or why_l == "cross" or why_r == "cross" then
                        esc.phase = "wait_clear"; esc.wait_started_ms = now_ms; esc.wait_check_at_ms = now_ms + 250.0
                        vise.log(string.format("fsd: escape waiting traffic (L=%s R=%s)", why_l, why_r))
                    else
                        esc.cd_until_ms = now_ms + 10000.0
                        vise.log(string.format("fsd: escape skipped (L=%s R=%s)", why_l, why_r))
                    end
                end
            else
                esc.still_ms = math.max(0.0, esc.still_ms - dt * 500.0)
            end
        elseif esc.phase == "wait_clear" then
            local ok_tl_w, at_tl_w = try_call("VEHICLE::IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS", "h->b", veh)
            local is_tl_w = ok_tl_w and at_tl_w == true
            local ag_now = if radar_fresh() then rgap("ag", "ad", 4.8) else 999.0
            local as_now = if radar_fresh() then rnum("as", 99.0) else 99.0
            if ap_speed_mode <= 2 and is_tl_w then
                esc.phase = "idle"; esc.still_ms = 0.0; vise.log("fsd: escape wait canceled (red light)")
            elseif as_now >= 2.0 or ag_now >= 12.0 or speed > 2.0 then
                esc.phase = "idle"; esc.still_ms = 0.0; vise.log("fsd: escape wait canceled (traffic moved)")
            elseif (now_ms - esc.wait_started_ms) >= 3500.0 then
                esc.phase = "idle"; esc.cd_until_ms = now_ms + 7000.0; vise.log("fsd: escape wait timeout")
            elseif now_ms >= esc.wait_check_at_ms then
                esc.wait_check_at_ms = now_ms + 250.0
                local est_clear = clamp(rnum("ml", 4.8) + ag_now + rnum("al", 4.8) + 1.5, 8.5, 28.0)
                local ok_l, lat_l, _wl, onc_l = V2.esc_lane_ok(veh, 1, est_clear)
                local ok_r, lat_r, _wr, onc_r = V2.esc_lane_ok(veh, -1, est_clear)
                if ok_l and ok_r then
                    if onc_l and not onc_r then esc_begin(-1, ag_now, is_tl_w, lat_r, onc_r)
                    else esc_begin(1, ag_now, is_tl_w, lat_l, onc_l) end
                elseif ok_l then esc_begin(1, ag_now, is_tl_w, lat_l, onc_l)
                elseif ok_r then esc_begin(-1, ag_now, is_tl_w, lat_r, onc_r) end
            end
        elseif esc.phase == "reverse" then
            local elapsed_ms = now_ms - esc.started_ms
            local ok_p, rel_fwd, rel_lat, hdg_err, cx, cy, ux, uy = V2.esc_pose(veh)
            local rear_blocked = not select(1, V2.esc_rear_clear(veh, 1.1))
            local front_moved = radar_fresh() and rnum("as", 0.0) >= 2.5 and rgap("ag", "ad", 4.8) >= 12.0
            local onc_now, onc_why = V2.esc_live_oncoming(esc.dir, esc.target_lat, 85.0, 65.0, cx, cy, ux, uy, rel_fwd)
            local ok_col, hit_now = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
            local hit_abort = (elapsed_ms > 300.0) and ok_col and hit_now == true
            local stalled = false
            if ok_p and (now_ms - esc.prog_at_ms) >= 600.0 then
                if flat_dist(cx, cy, esc.prog_x, esc.prog_y) < 0.25 then stalled = true end
                esc.prog_x, esc.prog_y, esc.prog_at_ms = cx, cy, now_ms
            end
            if not ok_p or front_moved then esc_finish("rev_canceled_moved", true)
            elseif onc_now then esc_finish("rev_abort_" .. onc_why, false)
            elseif hit_abort then esc_finish(string.format("rev_collision fwd=%.1f", rel_fwd), false)
            elseif stalled or rear_blocked or rel_fwd <= -esc.rev_need or elapsed_ms >= 2200.0 then
                try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                local total_gap = esc.ag_init + math.max(0.0, -rel_fwd)
                if (stalled and total_gap < 2.8) or total_gap < 2.5 then
                    esc_finish(string.format("rev_short fwd=%.1f gap=%.1f deg=%.0f", rel_fwd, total_gap, math.deg(hdg_err)), false)
                else
                    esc.phase = "pull_out"; esc.started_ms = now_ms; esc.log_at_ms = now_ms + 500.0
                    esc.prog_x, esc.prog_y, esc.prog_at_ms = cx, cy, now_ms
                    vise.log(string.format("fsd: escape -> pull_out (fwd=%.1f lat=%.1f deg=%.0f rear_blk=%s)", rel_fwd, rel_lat, math.deg(hdg_err), tostring(rear_blocked)))
                end
            else
                local want_h = if (esc.ag_init + math.max(0.0, -rel_fwd)) < 1.0 then 0.0 else (esc.dir * 0.44)
                local steer = clamp(-(want_h - hdg_err) * 2.6, -0.88, 0.88)
                share = 0.0; set_steer_bias(veh, steer)
                try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, -2.5, false)
                if now_ms >= esc.log_at_ms then
                    esc.log_at_ms = now_ms + 600.0
                    vise.log(string.format("fsd: esc rev fwd=%.1f lat=%.1f deg=%.0f steer=%.2f spd=%.1f", rel_fwd, rel_lat, math.deg(hdg_err), steer, speed))
                end
            end
        elseif esc.phase == "pull_out" then
            local elapsed_ms = now_ms - esc.started_ms
            local ok_p, rel_fwd, rel_lat, hdg_err, cx, cy, ux, uy = V2.esc_pose(veh)
            if not ok_p then
                esc_finish("po_no_pose", false)
            else
                local target_lat = esc.dir * esc.target_lat
                local lat_err = target_lat - rel_lat
                local ok_col, hit_now = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
                local hit_abort = (elapsed_ms > 350.0) and ok_col and hit_now == true
                local stalled = false
                if (now_ms - esc.prog_at_ms) >= 600.0 then
                    if flat_dist(cx, cy, esc.prog_x, esc.prog_y) < 0.35 then stalled = true end
                    esc.prog_x, esc.prog_y, esc.prog_at_ms = cx, cy, now_ms
                end
                local new_obs = (math.abs(rel_lat) >= 1.5 and math.abs(hdg_err) < 0.35) and V2.esc_new_obstacle_ahead(cx, cy, ux, uy, 4.0)
                local early_onc, early_why = false, ""
                if math.abs(rel_lat) < 1.3 then early_onc, early_why = V2.esc_live_oncoming(esc.dir, esc.target_lat, 70.0, 58.0, cx, cy, ux, uy, rel_fwd) end
                local late_onc = (esc.is_oncoming and math.abs(rel_lat) >= 1.3) and select(1, V2.esc_live_oncoming(esc.dir, esc.target_lat, 50.0, 48.0, cx, cy, ux, uy, rel_fwd))
                local need_fwd = if late_onc then (esc.obs_clear - 1.2) else esc.obs_clear
                if (rel_fwd >= need_fwd) and (math.abs(lat_err) < 0.70) and (math.abs(hdg_err) < 0.16) then
                    if esc.is_oncoming then
                        if V2.esc_orig_lane_clear(cx, cy, ux, uy, rel_fwd) then
                            esc.phase = "merge_back"; esc.started_ms = now_ms; esc.log_at_ms = now_ms + 500.0
                            esc.prog_x, esc.prog_y, esc.prog_at_ms = cx, cy, now_ms
                            vise.log(string.format("fsd: escape -> merge_back (fwd=%.1f lat=%.1f deg=%.0f)", rel_fwd, rel_lat, math.deg(hdg_err)))
                        else
                            esc_finish(string.format("done_onc_open fwd=%.1f lat=%.1f deg=%.0f %.1fs", rel_fwd, rel_lat, math.deg(hdg_err), elapsed_ms / 1000.0), true, true)
                        end
                    else
                        esc_finish(string.format("done fwd=%.1f lat=%.1f deg=%.0f %.1fs", rel_fwd, rel_lat, math.deg(hdg_err), elapsed_ms / 1000.0), true, false)
                    end
                elseif early_onc then esc_finish("po_abort_" .. early_why, false)
                elseif hit_abort or stalled or new_obs or elapsed_ms >= 7800.0 then
                    esc_finish(string.format("abort fwd=%.1f lat=%.1f deg=%.0f col=%s stall=%s obs=%s %.1fs", rel_fwd, rel_lat, math.deg(hdg_err), tostring(hit_abort), tostring(stalled), tostring(new_obs), elapsed_ms / 1000.0), false)
                else
                    local clear_w = (esc.mw_init + esc.aw_init) * 0.5 + 0.65
                    local in_lane_f = clamp(math.abs(rel_lat) / math.max(esc.target_lat, 2.5), 0.0, 1.0)
                    local want_h, steer, cmd_v
                    if math.abs(rel_lat) < clear_w and rel_fwd < (esc.ag_init + 2.2) then
                        want_h = clamp(math.atan2(lat_err, 2.6), -0.88, 0.88)
                        steer = clamp(V2.angle_diff(want_h, hdg_err) * 3.2, -0.95, 0.95)
                        cmd_v = 4.0
                    else
                        want_h = clamp(math.atan2(lat_err, 4.2 + 3.8 * in_lane_f), -0.70, 0.70)
                        steer = clamp(V2.angle_diff(want_h, hdg_err) * 2.6, -0.85, 0.85)
                        cmd_v = if late_onc then 7.2 else (4.8 + 1.7 * in_lane_f)
                    end
                    share = 0.0; set_steer_bias(veh, steer)
                    try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, cmd_v, false)
                    if now_ms >= esc.log_at_ms then
                        esc.log_at_ms = now_ms + 600.0
                        vise.log(string.format("fsd: esc po fwd=%.1f lat=%.1f deg=%.0f want=%.0f steer=%.2f spd=%.1f", rel_fwd, rel_lat, math.deg(hdg_err), math.deg(want_h), steer, speed))
                    end
                end
            end
        elseif esc.phase == "merge_back" then
            local elapsed_ms = now_ms - esc.started_ms
            local ok_p, rel_fwd, rel_lat, hdg_err, cx, cy, ux, uy = V2.esc_pose(veh)
            if not ok_p then
                esc_finish("mb_no_pose", false)
            else
                local ok_col, hit_now = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
                local hit_abort = (elapsed_ms > 300.0) and ok_col and hit_now == true
                local stalled = false
                if (now_ms - esc.prog_at_ms) >= 600.0 then
                    if flat_dist(cx, cy, esc.prog_x, esc.prog_y) < 0.35 then stalled = true end
                    esc.prog_x, esc.prog_y, esc.prog_at_ms = cx, cy, now_ms
                end
                local new_obs = V2.esc_new_obstacle_ahead(cx, cy, ux, uy, 4.0)
                if math.abs(rel_lat) < 0.60 and math.abs(hdg_err) < 0.14 then
                    esc_finish(string.format("done_merged fwd=%.1f lat=%.1f deg=%.0f %.1fs", rel_fwd, rel_lat, math.deg(hdg_err), elapsed_ms / 1000.0), true, false)
                elseif hit_abort or stalled or new_obs or elapsed_ms >= 4000.0 then
                    esc_finish(string.format("mb_end fwd=%.1f lat=%.1f deg=%.0f col=%s stall=%s obs=%s %.1fs", rel_fwd, rel_lat, math.deg(hdg_err), tostring(hit_abort), tostring(stalled), tostring(new_obs), elapsed_ms / 1000.0), not (hit_abort or stalled), math.abs(rel_lat) >= 1.4)
                else
                    local want_h = clamp(math.atan2(-rel_lat, 6.5), -0.52, 0.52)
                    local steer = clamp(V2.angle_diff(want_h, hdg_err) * 2.4, -0.75, 0.75)
                    share = 0.0; set_steer_bias(veh, steer)
                    try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 6.5, false)
                    if now_ms >= esc.log_at_ms then
                        esc.log_at_ms = now_ms + 600.0
                        vise.log(string.format("fsd: esc mb fwd=%.1f lat=%.1f deg=%.0f want=%.0f steer=%.2f spd=%.1f", rel_fwd, rel_lat, math.deg(hdg_err), math.deg(want_h), steer, speed))
                    end
                end
            end
        end
    elseif esc.phase ~= "idle" then
        set_steer_bias(veh, 0.0)
        V2.esc_reset()
    end

    -- Refresh maneuver guard AFTER V2.esc ran (covers reverse, pull_out, and merge_back).
    local esc_maneuver = (V2.esc.phase == "reverse" or V2.esc.phase == "pull_out" or V2.esc.phase == "merge_back")

    -- Targeted traffic-light reverse guard (Street/Cruise) + rear-collision guard (all modes):
    --   * Never blocks real reversing off-road (garages/parking), within 8 s of a collision, or off-light when blocked ahead.
    --   * Blocks ANY reverse speed at red lights (even when queued behind another car!) and the first 2.5 s of green-light launch.
    --   * Blocks reversing into a vehicle detected behind us (< 8 m real bumper gap), except during controlled escape reverse.
    if state.auto == 2 and not ap_parking and on and is_land and not esc_maneuver then
        local ok_hit, did_hit = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
        if ok_hit and did_hit == true then
            rt.ap_hit_until_ms = now_ms + 8000.0
            rt.ap_light_guard_until_ms = 0.0
            rt.ap_tl_still_since_ms = -1.0
        end

        if ap_speed_mode <= 2 and now_ms > rt.ap_hit_until_ms then
            local ok_tl, at_light = try_call("VEHICLE::IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS", "h->b", veh)
            local is_at_light = ok_tl and at_light == true
            if is_at_light then
                -- Always guard traffic lights in Street/Cruise (even 2nd/3rd in queue behind another car).
                rt.ap_light_guard_until_ms = now_ms + 2500.0
            elseif not radar_car_ahead(12.0) then
                if speed < 0.25 then
                    if rt.ap_tl_still_since_ms < 0.0 then
                        rt.ap_tl_still_since_ms = now_ms
                    end
                    if (now_ms - rt.ap_tl_still_since_ms) >= 1500.0 then
                        local ok_rp, rpx, rpy, rpz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
                        if ok_rp and is_finite(rpx) and is_finite(rpy) and is_finite(rpz) then
                            local ok_rd, on_road = try_call("PATH::IS_POINT_ON_ROAD", "v3->b", rpx, rpy, rpz)
                            if ok_rd and on_road == true then
                                rt.ap_light_guard_until_ms = now_ms + 2500.0
                            end
                        end
                    end
                elseif speed > 2.5 then
                    rt.ap_tl_still_since_ms = -1.0
                end
            end
        elseif speed > 2.5 or ap_speed_mode > 2 then
            rt.ap_tl_still_since_ms = -1.0
        end

        if speed > 0.01 then
            local ok_rv, rvx, rvy, rvz = try_call("ENTITY::GET_ENTITY_SPEED_VECTOR", "h,b->v3", veh, false)
            local ok_rf, rfx, rfy, rfz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
            if ok_rv and ok_rf and is_finite(rvx) and is_finite(rvy) and is_finite(rvz) and is_finite(rfx) and is_finite(rfy) and is_finite(rfz) then
                local fwd_spd = rvx * rfx + rvy * rfy + rvz * rfz
                if fwd_spd < -0.02 then
                    local behind = radar_car_behind(8.0)
                    local light_guard = (ap_speed_mode <= 2) and (now_ms > rt.ap_hit_until_ms) and (now_ms < rt.ap_light_guard_until_ms)
                    if behind or light_guard then
                        share = 0.0
                        try_call("ENTITY::SET_ENTITY_VELOCITY", "h,v3->", veh, 0.0, 0.0, rvz)
                        try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, 0.0, false)
                        if now_ms >= rt.ap_rev_log_at_ms then
                            rt.ap_rev_log_at_ms = now_ms + 3000.0
                            vise.log(string.format(
                                "fsd: blocked %s reverse (%.1f km/h, behind=%s)",
                                if light_guard then "traffic-light" else "rear-guard",
                                -fwd_spd * 3.6,
                                tostring(behind)
                            ))
                        end
                    end
                elseif fwd_spd > 2.5 and now_ms >= rt.ap_light_guard_until_ms then
                    rt.ap_tl_still_since_ms = -1.0
                end
            end
        end
    end

    -- Fast/Race autodrive assist: smooth arrival braking ramp + cornering throttle/brake + lateral damping (land only).
    local ap_brake_decel = 0.0
    local ap_turn_rate = 0.0
    if state.auto == 2 and not ap_parking and on and is_land and not esc_maneuver then
        local ok_ac, acx, acy, acz = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
        -- 1. Arrival ramp: use true remaining polyline distance + Z check (never false-slows on overpasses).
        if ok_ac and is_finite(acx) and is_finite(acy) and is_finite(acz) and ap_wp_x ~= nil and ap_wp_y ~= nil then
            local dist, z_ok = remaining_route_dist(acx, acy, acz)
            if z_ok and dist < AP_APPROACH_DIST then
                local t = clamp((dist - PARK_TRIGGER_DIST) / (AP_APPROACH_DIST - PARK_TRIGGER_DIST), 0.0, 1.0)
                local max_approach = if ap_cap ~= nil then ap_cap else 38.0
                local target_spd = AP_HANDOFF_SPEED + t * (max_approach - AP_HANDOFF_SPEED)
                share = math.min(share, hold_power(2, target_spd, speed, 0.0))
                if speed > target_spd + 3.0 then
                    ap_brake_decel = math.max(ap_brake_decel, clamp((speed - target_spd) * 0.65, 0.0, 6.5))
                end
            end
        end
        -- 2. Anticipatory GPS turn & ramp braking + cornering assist (Fast/Race; scales per learned car profile & powerful/heavy margins).
        local bold_room = 1.0
        if ap_speed_mode >= 3 then
            local heavy_t = 0.0
            local my_len = 4.8
            if radar_fresh() then
                my_len = rnum("ml", 4.8)
                local my_wid = rnum("mw", 1.95)
                heavy_t = clamp(math.max((my_len - 5.2) / 3.0, (my_wid - 2.15) / 0.55), 0.0, 1.0)
            end
            local cprof = V2.car_get_profile(veh, state.kind, heavy_t)
            local bold = clamp((tonumber(cprof.pulls) or 0.9) / 1.4, 1.0, 1.4)
            bold_room = clamp(1.0 + 0.18 * (bold - 1.0) + 0.08 * math.max(my_len - 4.8, 0.0), 1.0, 1.32)
            local base_g = if state.kind == 2 then V2.BEND_GRIP_BIKE else V2.BEND_GRIP_CAR
            local eff_grip = clamp((cprof.holds * 0.68) / (1.0 + 0.10 * (bold - 1.0)), if state.kind == 2 then 4.5 else 5.5, if state.kind == 2 then 9.5 else 11.5)
            local eff_brake = clamp(cprof.brakes * (5.2 / 9.0) * (1.0 - 0.18 * heavy_t), 3.0, 7.5)
            local grip_ratio = clamp(math.sqrt(eff_grip / base_g), 0.72, 1.08)
            if speed > 9.0 then
                local t_dir, t_ang, t_dist = get_upcoming_gps_turn(veh, speed, 20.0)
                if t_dir ~= 0 and t_ang >= 25.0 and t_dist < 225.0 then
                    local corner_target = clamp(28.0 - (t_ang - 15.0) * 0.48, 10.5, 24.0) * grip_ratio
                    if speed > corner_target + 1.0 then
                        local rem_t = math.max(t_dist - 16.0, 0.0)
                        local v_allow = math.sqrt(corner_target * corner_target + 2.0 * eff_brake * rem_t)
                        if speed > v_allow then
                            share = math.min(share, clamp((v_allow - speed + 1.5) / 5.0, 0.04, 0.45))
                            ap_brake_decel = math.max(ap_brake_decel, clamp(eff_brake * 0.55 + (speed - v_allow) * 1.35, 2.0, 9.0))
                        elseif speed > v_allow - 2.0 then
                            share = math.min(share, 0.55)
                        end
                    end
                end
                -- Smoothed, inside/outside-aware, backward-propagated bend lookahead using learned grip & braking.
                if gps_event_active() and type(st_wh.gps.pts) == "table" then
                    local bend_v = V2.bend_speed_limit(st_wh.gps.pts, state.kind, eff_grip, eff_brake)
                    if is_finite(bend_v) and speed > bend_v + 0.5 then
                        share = math.min(share, clamp((bend_v - speed + 1.5) / 5.0, 0.04, 0.45))
                        ap_brake_decel = math.max(ap_brake_decel, clamp(eff_brake * 0.55 + (speed - bend_v) * 1.35, 1.8, 9.0))
                    elseif is_finite(bend_v) and speed > bend_v - 1.5 then
                        share = math.min(share, 0.55)
                    end
                end
            end
            local ok_fv, fvx, fvy, _fvz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
            if ok_fv and is_finite(fvx) and is_finite(fvy) then
                local flen = math.sqrt(fvx * fvx + fvy * fvy)
                if flen > 0.001 then
                    local nx, ny = fvx / flen, fvy / flen
                    if ap_prev_fx ~= nil and ap_prev_fy ~= nil and dt >= 0.004 and dt <= 0.1 then
                        local dot = clamp(nx * ap_prev_fx + ny * ap_prev_fy, -1.0, 1.0)
                        local turn_rate = math.acos(dot) / dt -- rad/s
                        ap_turn_rate = turn_rate
                        if speed > 18.0 and turn_rate > 0.42 then
                            -- Catches sweeping exit ramps early before hitting the outer guardrail.
                            local severity = clamp((turn_rate - 0.42) / 0.75, 0.0, 1.0)
                            share = math.min(share, clamp(1.0 - 0.58 * severity, 0.35, 1.0))
                            local excess = math.max(0.0, speed - (29.0 - 11.0 * severity))
                            if excess > 0.5 then
                                ap_brake_decel = math.max(ap_brake_decel, clamp(excess * 0.45 * severity + 1.4 * severity, 0.0, 5.2))
                            end
                        end
                    end
                    ap_prev_fx, ap_prev_fy = nx, ny
                end
            end
        else
            ap_prev_fx, ap_prev_fy = nil, nil
        end
        -- 2b. Dynamic Fast/Race aggressiveness: 60% in sharp curves (upcoming GPS turn >= 30 deg or strong cornering), 100% otherwise.
        if ap_speed_mode >= 3 and me ~= nil then
            local curve_aggr = false
            local curve_why = ""
            local c_dir, c_ang, c_dist = get_upcoming_gps_turn(veh, speed, 20.0)
            local c_look = clamp(55.0 + speed * 2.2, 65.0, 150.0)
            if c_dir ~= 0 and c_ang >= 30.0 and c_dist <= c_look then
                curve_aggr = true
                curve_why = string.format("gps %.0fdeg/%.0fm", c_ang, c_dist)
            elseif speed > 12.0 and ap_turn_rate > 0.42 then
                curve_aggr = true
                curve_why = "turn_rate"
            end
            if curve_aggr then
                st_wh.race_aggr_hold_until_ms = now_ms + 500.0
            end
            local want_aggr = if curve_aggr or now_ms < (tonumber(st_wh.race_aggr_hold_until_ms) or 0.0) then 0.6 else 1.0
            if st_wh.race_aggr_live ~= want_aggr then
                st_wh.race_aggr_live = want_aggr
                try_call("PED::SET_DRIVER_AGGRESSIVENESS", "h,f32->", me, want_aggr)
                if cfg.debug_log then
                    local mtag = if ap_speed_mode == 3 then "fast" else "race"
                    if want_aggr < 1.0 then
                        vise.log("fsd: " .. mtag .. " aggr -> 60% (" .. curve_why .. ")")
                    else
                        vise.log("fsd: " .. mtag .. " aggr -> 100% (clear)")
                    end
                end
            end
        elseif st_wh.race_aggr_live ~= nil then
            st_wh.race_aggr_live = nil
            st_wh.race_aggr_hold_until_ms = 0.0
        end
        -- 3. Emergency collision braking (active BOTH in cruise and as a last-second safety net during overtakes)
        --    + comfortable stopped-queue gap using REAL bumper-to-bumper distance (adapts to bikes, cars & long trucks).
        if radar_fresh() then
            local r_ag = rgap("ag", "ad", 4.8)
            local r_as = rnum("as", -1.0)
            local r_asd = rnum("asd", 0.0)
            local r_spd = rnum("spd", speed)
            if ap_overtake_took_task then
                -- Mid-overtake collision safety net (only when a scripted task took control, never visual-only UI).
                if r_as >= 0.0 then
                    local r_closing = if r_asd >= 0.5
                        then (r_spd - r_as)
                        elseif r_asd <= -0.5 then (r_spd + r_as)
                        else r_spd
                    local gap = math.max(r_ag, 0.3)
                    local ttc = if r_closing > 0.5 then (gap / r_closing) else 99.0
                    local ov_age_ms = now_ms - ap_overtake_started_ms
                    local hard_abort = (r_ag < 5.0 and r_closing > 5.0)
                        or (r_asd <= -0.5 and r_ag < 16.0)
                        or (r_as < 1.5 and r_ag < 5.5 and r_spd > 4.5)
                    local mild_abort = (ov_age_ms > 1800.0 or r_closing >= 4.5)
                        and ((r_ag < 7.5 and r_closing > 3.5)
                            or (r_ag < 13.0 and r_closing > 6.0 and ttc < 1.05)
                            or (r_asd >= 0.5 and r_ag <= 4.2 and r_closing > 0.3))
                    if hard_abort or mild_abort then
                        stop_overtake(me, veh, "collision_risk")
                        share = math.min(share, 0.05)
                        ap_brake_decel = math.max(ap_brake_decel, 8.5)
                        if r_ag < 5.0 and speed > 2.5 then
                            try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, math.max(0.0, speed - 9.0 * dt), false)
                        end
                    elseif r_asd >= 0.5 and r_ag < 32.0 and r_closing > 2.5 then
                        -- Hold back acceleration while still lined up directly behind the target car
                        -- (prevents rocketing straight into its tail before the AI finishes steering into the pass lane).
                        local open_t = clamp((r_ag - 10.0) / 18.0, 0.15, 0.65)
                        share = math.min(share, open_t)
                        if r_closing > 5.0 and r_ag < 22.0 then
                            ap_brake_decel = math.max(ap_brake_decel, clamp(r_closing * 0.65, 2.0, 6.5))
                        end
                    elseif r_asd >= 0.5 and r_as >= 2.0 and r_ag < 9.5 and r_spd > 5.0 and r_spd >= (r_as - 1.2) then
                        -- Open a clean ~10-12 m real gap when launching too close so the AI has angle to pull out.
                        local open_t = clamp((r_ag - 4.5) / 5.0, 0.18, 0.65)
                        share = math.min(share, open_t)
                        if r_ag < 7.0 and r_spd >= (r_as - 0.5) then
                            ap_brake_decel = math.max(ap_brake_decel, 1.5)
                        end
                    end
                elseif r_ag < 6.0 and r_spd > 6.0 then
                    stop_overtake(me, veh, "collision_risk")
                    share = math.min(share, 0.05)
                    ap_brake_decel = math.max(ap_brake_decel, 7.5)
                end
            elseif r_as >= 0.0 then
                -- Same direction: subtract speeds. Oncoming: ADD speeds. Crossing: use full speed.
                local r_closing = if r_asd >= 0.5
                    then (r_spd - r_as)
                    elseif r_asd <= -0.5 then (r_spd + r_as)
                    else r_spd
                -- Extrapolate gap between 10 Hz radar frames to eliminate staircase braking stutter.
                local dt_since_r = clamp((now_ms - ap_radar_at_ms) / 1000.0, 0.0, 0.35)
                local r_ag_est = if r_asd >= 0.5 then math.max(0.0, r_ag - math.max(0.0, r_closing) * dt_since_r) else r_ag
                local ttc = if r_closing > 0.5 then (math.max(r_ag_est, 0.3) / r_closing) else 99.0
                if r_ag_est < math.min(38.0 * bold_room, 50.0) and r_closing > 7.5 and (ttc < math.min(1.65 * bold_room, 2.15) or (r_ag_est < 9.0 * bold_room and r_closing > 5.0)) then
                    local ttc_top = math.min(1.70 * bold_room, 2.20)
                    local urg = clamp((ttc_top - ttc) / 1.10, 0.30, 1.0)
                    share = math.min(share, 0.05)
                    ap_brake_decel = math.max(ap_brake_decel, clamp(4.0 + 5.5 * urg, 4.0, 9.5))
                elseif r_asd < 0.5 and r_ag_est < 16.0 and r_spd >= 1.5 and (r_closing > 1.0 or r_ag_est < 7.0) then
                    -- Slow/stopped crossing (r_asd==0) or oncoming (r_asd==-1) obstacle directly in our lane.
                    share = math.min(share, 0.04)
                    ap_brake_decel = math.max(ap_brake_decel, clamp(3.8 + math.max(0.0, r_closing) * 0.9, 3.8, 9.0))
                elseif r_asd >= 0.5 and r_ag_est <= 8.0 and r_closing > 0.3 and r_spd >= 2.0 then
                    -- Real bumper tail-gap guard (works identically behind a bike, sedan, or 14 m semi trailer).
                    share = math.min(share, 0.08)
                    ap_brake_decel = math.max(ap_brake_decel, clamp(2.8 + r_closing * 1.6, 2.8, 8.0))
                elseif r_asd >= 0.5 and r_ag_est < 6.0 and r_as < 5.0 and (r_closing > 0.1 or (r_ag_est < 3.5 and r_spd > 0.8)) then
                    -- Low-speed bumper guard: ONLY when the lead vehicle is genuinely straight ahead (|lat| <= 1.25 m), never when half-sideways while steering around it.
                    local lead_center = true
                    if ap_radar ~= nil and type(ap_radar.cars) == "table" then
                        lead_center = false
                        for _, c in ipairs(ap_radar.cars) do
                            if type(c) == "table" and (tonumber(c[5]) or 0) >= 0.5 then
                                local clat = math.abs(tonumber(c[2]) or 999.0)
                                local cfwd = tonumber(c[1]) or -1.0
                                if cfwd >= 1.5 and clat <= 1.25 then
                                    lead_center = true
                                end
                                break
                            end
                        end
                    end
                    if lead_center then
                        share = math.min(share, 0.04)
                        ap_brake_decel = math.max(ap_brake_decel, clamp(3.5 + math.max(0.0, r_closing) * 1.6, 3.5, 8.5))
                        if r_ag_est < 3.5 and r_closing > 0.1 and speed > 0.3 then
                            try_call("VEHICLE::SET_VEHICLE_FORWARD_SPEED", "h,f32,b->", veh, math.max(r_as, speed - 9.0 * dt), false)
                        end
                    end
                elseif r_asd >= 0.5 and r_as >= 1.2 and r_ag_est < 18.0 and r_spd > 5.0 and r_spd >= (r_as - 1.2) then
                    -- Keep a comfortable ~18 m real cushion behind moving traffic.
                    local open_t = clamp((r_ag_est - 7.0) / 11.0, 0.18, 0.75)
                    share = math.min(share, open_t)
                    if r_ag_est < 12.0 and r_spd >= (r_as - 0.3) then
                        ap_brake_decel = math.max(ap_brake_decel, 2.2)
                    end
                end
                -- Native vehicle autopilot handles low-speed queue stops cleanly without brake/throttle tug-of-war.
            elseif r_ag < 9.0 and r_spd > 8.0 then
                -- Brand-new obstacle suddenly appearing right in front (< 9 m real gap).
                share = math.min(share, 0.15)
                ap_brake_decel = math.max(ap_brake_decel, 5.0)
            end
            -- Cross-traffic emergency braking: scan cars[] directly (no lc/rc gate so dead-center crossing cars are never missed).
            if r_spd > 4.0 and ap_radar ~= nil and type(ap_radar.cars) == "table" then
                local nearest_cross = 999.0
                for _, c in ipairs(ap_radar.cars) do
                    if type(c) == "table" and (tonumber(c[4]) or 9) == 0 then
                        local cfwd = tonumber(c[1]) or -1.0
                        local clat = math.abs(tonumber(c[2]) or 999.0)
                        local max_w = if r_spd > 8.0 then 4.0 else 2.4
                        local max_d = if r_spd > 8.0 then 35.0 else 15.0
                        if cfwd >= 3.0 and cfwd <= max_d and clat <= max_w and cfwd < nearest_cross then
                            nearest_cross = cfwd
                        end
                    end
                end
                if nearest_cross < 999.0 then
                    local ttc_cross = math.max(nearest_cross - 2.5, 0.3) / math.max(r_spd, 1.0)
                    if ttc_cross < 1.8 then
                        local urg = clamp((1.85 - ttc_cross) / 1.15, 0.35, 1.0)
                        share = math.min(share, 0.06)
                        ap_brake_decel = math.max(ap_brake_decel, clamp(3.8 + 5.2 * urg, 3.8, 9.0))
                    end
                end
            end
        end
        -- Gentle eased ramp-down (ADU kEase=3.5 m/s2, 2.5s) on sudden road-limit drops ONLY when no curve/emergency braking is active.
        if now_ms < st_wh.ease_drop_until_ms and ap_brake_decel <= 0.1 and ap_cap ~= nil and speed > ap_cap + 2.5 then
            ap_brake_decel = clamp((speed - ap_cap) * 0.45, 0.0, V2.EASE_DECEL)
        end
        if speed > 27.8 and ap_brake_decel > 0.1 then
            if ap_turn_rate > 0.25 then
                ap_brake_decel = math.min(ap_brake_decel, 6.0)
                if ap_brake_decel < 4.0 then
                    share = math.max(share, 0.25)
                end
            else
                ap_brake_decel = math.min(ap_brake_decel, 9.0)
            end
        end
        -- Apply longitudinal braking when all wheels are grounded (down to ~2 km/h when guarding close bumpers).
        V2.car_last_brake_cmd = ap_brake_decel
        if ap_brake_decel > 0.1 and speed > 0.5 then
            local ok_aw, on_ground = try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
            if ok_aw and on_ground == true then
                try_call(
                    "ENTITY::APPLY_FORCE_TO_ENTITY_CENTER_OF_MASS",
                    "h,i32,v3,u64,b,b,b->",
                    veh,
                    0,
                    0.0,
                    -ap_brake_decel,
                    0.0,
                    ZERO_U64,
                    true,
                    true,
                    true
                )
            end
        end
    else
        V2.car_last_brake_cmd = 0.0
        ap_prev_fx, ap_prev_fy = nil, nil
    end

    -- Real-time per-model vehicle learning (runs for manual, AI, and FSD driving on cars & bikes).
    local learn_heavy_t = 0.0
    if radar_fresh() then
        local my_len = rnum("ml", 4.8)
        local my_wid = rnum("mw", 1.95)
        learn_heavy_t = clamp(math.max((my_len - 5.2) / 3.0, (my_wid - 2.15) / 0.55), 0.0, 1.0)
    end
    V2.car_learn_tick(veh, dt, state.kind, learn_heavy_t)

    -- Engine power multiplier.
    local power = if on and state.auto == 2 then share else 1.0
    if power ~= 1.0 or state.powered then
        try_call("VEHICLE::SET_VEHICLE_CHEAT_POWER_INCREASE", "h,f32->", veh, power)
        state.powered = (power ~= 1.0)
    end

    -- FSD-only anti-drift steadying: active exclusively while GPS Autodrive runs (cars full, bikes half).
    -- Automatically turns off on arrival, parking, or driver takeover (100% vanilla manual handling).
    local land_ok = (state.kind == 1 or state.kind == 2)
    local ap_steady = on and cfg.antidrift and state.auto == 2 and not ap_parking and land_ok and not esc_maneuver

    local ok_at, ax, ay, az = try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local was_x, was_y, was_z = state.at_x, state.at_y, state.at_z
    if ok_at and is_finite(ax) and is_finite(ay) and is_finite(az) then
        state.at_x, state.at_y, state.at_z = ax, ay, az
    else
        state.at_x, state.at_y, state.at_z = nil, nil, nil
    end

    if ap_steady then
        local ok_col, hit = try_call("ENTITY::HAS_ENTITY_COLLIDED_WITH_ANYTHING", "h->b", veh)
        if ok_col and hit == true then
            state.rest_until = now_ms + 500.0
        end

        local vx: number?, vy: number?, vz: number? = nil, nil, nil
        local ok_vel, svx, svy, svz = try_call("ENTITY::GET_ENTITY_SPEED_VECTOR", "h,b->v3", veh, false)
        if ok_vel and is_finite(svx) and is_finite(svy) and is_finite(svz) and believable(svx, svy, svz, speed) then
            vx, vy, vz = svx, svy, svz
        elseif ok_at and was_x ~= nil and was_y ~= nil and was_z ~= nil and dt >= 0.004 and dt <= 0.1 then
            local dvx = (ax - was_x) / dt
            local dvy = (ay - was_y) / dt
            local dvz = (az - was_z) / dt
            if believable(dvx, dvy, dvz, speed) then
                vx, vy, vz = dvx, dvy, dvz
            end
        end

        local ok_fwd, fx, fy, fz = try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
        local handbraking = ((read_control(veh, HANDBRAKE_KEY) or 0.0) > 0.1) or key_down("SPACE")

        if vx ~= nil and vy ~= nil and vz ~= nil and ok_fwd and is_finite(fx) and is_finite(fy) and is_finite(fz)
            and speed > 2.0 and now_ms >= state.rest_until and not handbraking
        then
            local side, forward = across_along(vx, vy, vz, fx, fy, fz)
            local push = 0.0
            if is_finite(side) and is_finite(forward) and forward >= 0.5 and side ~= 0.0 then
                local slip = math.deg(math.atan2(math.abs(side), forward))
                -- Tiny 4 deg natural slip deadzone (smoothly blended to full strength by 8 deg) so corners rotate crisply without sliding out.
                local low_slip = clamp((slip - 4.0) / 4.0, 0.0, 1.0)
                local mag = math.min(16.0 * math.abs(side), 38.0) * low_slip * fade(slip, 60.0, 82.0)
                push = if side > 0.0 then -mag else mag
            end
            if push ~= 0.0 then
                local ok_rain, rain = try_call("MISC::GET_RAIN_LEVEL", "->f32")
                if ok_rain and is_finite(rain) then
                    push *= wet_factor(rain)
                end
            end
            if state.kind == 2 then
                push *= B.BIKE_SHARE
            end
            push = clamp(push, -38.0, 38.0)
            if push ~= 0.0 then
                local ok_w, all_wheels = try_call("VEHICLE::IS_VEHICLE_ON_ALL_WHEELS", "h->b", veh)
                if ok_w and all_wheels == true then
                    state.helped += 1
                    state.peak = math.max(state.peak, math.abs(push))
                    V2.antidrift_at_ms = now_ms
                    try_call(
                        "ENTITY::APPLY_FORCE_TO_ENTITY_CENTER_OF_MASS",
                        "h,i32,v3,u64,b,b,b->",
                        veh,
                        0,
                        push,
                        0.0,
                        0.0,
                        ZERO_U64,
                        true,
                        true,
                        true
                    )
                end
            end
        end
    end

    ui_last_speed_kmh = speed * 3.6
    st_wh.hdg_deg = V2.heading_deg(veh)
    if ok_at and is_finite(az) then
        st_wh.alt_m = V2.height_agl(veh, az, ax, ay)
    else
        st_wh.alt_m = 0.0
    end
    do
        local ok_wp_u, wp_u = try_call("MAP::IS_WAYPOINT_ACTIVE", "->b")
        st_wh.wp_active = (ok_wp_u and wp_u == true)
    end
    do
        local sl = read_road_limit_cached(veh)
        ui_last_limit_kmh = if sl > 1.0 and is_land then sl * 3.6 else 0.0
    end
    ui_last_gap_m = if radar_fresh() then rgap("ag", "ad", 4.8) else 999.0
    ui_last_dest_left_m = -1.0
    if state.auto == 2 and ok_at and is_finite(ax) and is_finite(ay) and is_finite(az) then
        if is_land and gps_event_active() and is_finite(tonumber((state :: any).gps.rem_m)) then
            ui_last_dest_left_m = tonumber((state :: any).gps.rem_m) :: number
        elseif ap_dest_x ~= nil and ap_dest_y ~= nil and state.kind >= 3 then
            ui_last_dest_left_m = flat_dist(ax, ay, ap_dest_x, ap_dest_y)
        elseif ap_wp_x ~= nil and ap_wp_y ~= nil then
            ui_last_dest_left_m = flat_dist(ax, ay, ap_wp_x, ap_wp_y)
        end
    end
    if is_land and ap_speed_mode <= 2 and state.auto == 2 and speed < 0.35 then
        local ok_tl2, at_tl2 = try_call("VEHICLE::IS_VEHICLE_STOPPED_AT_TRAFFIC_LIGHTS", "h->b", veh)
        ui_at_red_light = ok_tl2 and at_tl2 == true
    else
        ui_at_red_light = false
    end
    (state :: any).ui_braking = (state.auto == 2) and is_land and ((ap_brake_decel > 0.35) or ui_at_red_light)
    if state.auto ~= 2 then
        ui_status_id = "off"
    elseif state.kind == 4 and st_wh.air_landing then
        ui_status_id = "landing"
    elseif ap_parking then
        ui_status_id = "parking"
    elseif state.kind == 4 or state.kind == 5 then
        ui_status_id = "air_cruise"
    elseif ap_overtake_dir ~= 0 or esc_maneuver then
        ui_status_id = "overtake"
    elseif now_ms < ui_oncoming_wait_until_ms then
        ui_status_id = "oncoming"
    elseif ui_at_red_light or (is_land and speed < 0.5 and ui_last_gap_m < 14.0) then
        ui_status_id = "light"
    else
        ui_status_id = "cruise"
    end

    if cfg.debug_log and now_ms >= state.summary_at then
        state.summary_at = now_ms + 60000.0
        if state.helped > 0 then
            vise.log(string.format("fsd: anti-drift %d ticks in last minute, peak %.1f m/s^2", state.helped, state.peak))
        end
        state.helped = 0
        state.peak = 0.0
    end


end

-- ---- lifecycle & Coil FSD event-bus bridge ----------------------------------------------------------------
vise.log("fsd: Coil FSD v2.2.0 loaded (F1 panel | LB+D-Pad L/R or Numpad 1 | W/S or LT/RT to cancel)")

local function cycle_autodrive(dir: number)
    if not cfg.on then
        return
    end
    if state.auto == 0 then
        ap_speed_mode = clamp(cfg.default_mode, 1, #AP_MODE_NAMES)
        ask = 2
    elseif state.auto == 2 then
        if state.kind == 3 then
            return
        end
        local nxt = ap_speed_mode + dir
        if nxt > #AP_MODE_NAMES then
            nxt = 1
        elseif nxt < 1 then
            nxt = #AP_MODE_NAMES
        end
        ap_speed_mode = nxt
        cfg.default_mode = nxt
        save_cfg()
        ap_pace_changed = true
        local es = cfg.language == "es"
        emit_toast(
            V2.mode_label(state.kind, ap_speed_mode),
            if es then "Modo cambiado" else "Speed profile updated",
            "blue",
            1600.0,
            false
        )
    else
        ask = 2
    end
end

local function emit_hud_state(force: boolean?)
    if not force and now_ms < ui_hud_emit_at_ms then
        return
    end
    ui_hud_emit_at_ms = now_ms + 66.0 -- ~15 Hz
    local st_h: any = state
    emit_event("fsd:hud", {
        in_veh = state.car ~= nil,
        kind = state.kind,
        engaged = state.auto == 2,
        parking = ap_parking,
        mode = ap_speed_mode,
        spd = ui_last_speed_kmh,
        lim = ui_last_limit_kmh,
        gap = ui_last_gap_m,
        blinker = ap_blinker,
        state_id = ui_status_id,
        overtake_dir = ap_overtake_dir,
        dest_left = ui_last_dest_left_m,
        alt_m = st_h.alt_m,
        hdg_deg = st_h.hdg_deg,
        wp_active = st_h.wp_active,
        cfg_heli_alt = cfg.heli_alt,
        cfg_on = cfg.on,
        cfg_default_mode = cfg.default_mode,
        cfg_overtake = cfg.overtake,
        cfg_antidrift = cfg.antidrift,
        cfg_blinkers = cfg.blinkers,
        cfg_notifications = cfg.notifications,
        cfg_debug_log = cfg.debug_log,
        cfg_lang = cfg.language,
        kb_start_vk = cfg.kb_start_vk,
        kb_cancel_gas_vk = cfg.kb_cancel_gas_vk,
        kb_cancel_brake_vk = cfg.kb_cancel_brake_vk,
        pad_mod = cfg.pad_mod,
        pad_prev = cfg.pad_prev,
        pad_next = cfg.pad_next,
        pad_cancel_brake = cfg.pad_cancel_brake,
        pad_cancel_gas = cfg.pad_cancel_gas,
    })
end

-- Receive live settings / actions / keybinds from fsd-radar.asi's Tesla FSD ImGui panel
if vise.events ~= nil and type(vise.events.on) == "function" then
    vise.events.on("fsd:cmd", function(p: any)
        if type(p) ~= "table" then
            return
        end
        local cmd = p.cmd
        if cmd == "panel_state" then
            ui_panel_open = p.open == true
            return
        elseif cmd == "sync" then
            emit_hud_state(true)
            return
        elseif cmd == "engage" then
            if state.auto == 0 and cfg.on then
                ap_speed_mode = clamp(cfg.default_mode, 1, #AP_MODE_NAMES)
                ask = 2
            elseif state.auto == 2 then
                ask = 2
            end
        elseif cmd == "set_heli_alt" then
            local a = tonumber(p.val)
            if a ~= nil and is_finite(a) then
                cfg.heli_alt = clamp(math.floor(a), 30, 350)
                save_cfg()
                if state.auto == 2 and state.kind == 4 and not (state :: any).air_landing then
                    ap_pace_changed = true
                end
                emit_toast(string.format("%d m", cfg.heli_alt), if cfg.language == "es" then "Altura de crucero" else "Heli cruise altitude", "blue", 1500.0, false)
            end
        elseif cmd == "set_mode" then
            local m = tonumber(p.mode)
            if m ~= nil then
                local nm = clamp(math.floor(m), 1, #AP_MODE_NAMES)
                cfg.default_mode = nm
                ap_speed_mode = nm
                if state.auto == 2 and state.kind ~= 3 then
                    ap_pace_changed = true
                end
                save_cfg()
            end
        elseif cmd == "set_bool" then
            local k = p.key
            local v = p.val == true
            if k == "on" then
                cfg.on = v
                if not v and state.auto ~= 0 then
                    ask = 2
                end
            elseif k == "overtake" then
                cfg.overtake = v
            elseif k == "antidrift" then
                cfg.antidrift = v
            elseif k == "blinkers" then
                cfg.blinkers = v
                if not v and ap_blinker ~= 0 and state.car ~= nil then
                    set_ap_blinker(state.car, 0)
                end
            elseif k == "notifications" then
                cfg.notifications = v
            elseif k == "debug_log" then
                cfg.debug_log = v
            end
            save_cfg()
        elseif cmd == "set_str" then
            local k = p.key
            local v = p.val
            if type(v) == "string" and #v > 0 and #v <= 32 then
                if k == "language" and (v == "en" or v == "es") then
                    cfg.language = v
                elseif k == "pad_mod" then
                    cfg.pad_mod = v
                elseif k == "pad_prev" then
                    cfg.pad_prev = v
                elseif k == "pad_next" then
                    cfg.pad_next = v
                elseif k == "pad_cancel_brake" then
                    cfg.pad_cancel_brake = v
                elseif k == "pad_cancel_gas" then
                    cfg.pad_cancel_gas = v
                end
                save_cfg()
            end
        elseif cmd == "set_vk" then
            local k = p.key
            local v = tonumber(p.val)
            if v ~= nil and v >= 0 and v <= 255 then
                local iv = math.floor(v)
                if k == "kb_start_vk" then
                    cfg.kb_start_vk = iv
                elseif k == "kb_cancel_gas_vk" then
                    cfg.kb_cancel_gas_vk = iv
                elseif k == "kb_cancel_brake_vk" then
                    cfg.kb_cancel_brake_vk = iv
                end
                save_cfg()
            end
        end
        emit_hud_state(true)
    end)
end

local game_paused = false

local function check_game_paused(step_dt: number): boolean
    if not vise.native.available() then
        return false
    end
    local ok_gt, gt = try_call("MISC::GET_GAME_TIMER", "->i32")
    if ok_gt and is_finite(gt) then
        if gt == rt.last_game_timer_ms then
            rt.same_game_timer_s += step_dt
            if rt.same_game_timer_s >= 0.08 then
                game_paused = true
            end
        else
            rt.last_game_timer_ms = gt
            rt.same_game_timer_s = 0.0
            game_paused = false
        end
    else
        game_paused = false
        rt.same_game_timer_s = 0.0
    end
    if game_paused ~= rt.was_game_paused then
        rt.was_game_paused = game_paused
        if game_paused and V2.esc.phase ~= "idle" then
            V2.esc.paused_abort = true
        end
        if cfg.debug_log then
            vise.log(if game_paused then "fsd: game paused (holding ticks)" else "fsd: game resumed")
        end
    end
    return game_paused
end

vise.on_tick(function(dt: number)
    local step_dt = clamp(if is_finite(dt) and dt > 0.0 then dt else (1.0 / 60.0), 0.001, 0.1)

    if check_game_paused(step_dt) then
        ui_poll_panel_keys()
        emit_hud_state(false)
        return
    end
    ui_poll_panel_keys()

    now_ms += step_dt * 1000.0

    -- Only process driving hotkeys while the F1 settings panel is closed (and inside a vehicle for pad combos).
    if not ui_panel_open then
        local pad_mod_ok = (cfg.pad_mod == "NONE" or cfg.pad_mod == "" or pad_down(cfg.pad_mod))
        local pad_next_p = if cfg.pad_next ~= "NONE" and cfg.pad_next ~= "" then pad_pressed(cfg.pad_next) else false
        local pad_prev_p = if cfg.pad_prev ~= "NONE" and cfg.pad_prev ~= "" then pad_pressed(cfg.pad_prev) else false
        if state.car ~= nil and pad_mod_ok then
            if pad_next_p then
                cycle_autodrive(1)
            elseif pad_prev_p then
                cycle_autodrive(-1)
            end
            -- Live helicopter altitude presets via LB + D-Pad Up / Down (documented free!).
            if state.kind == 4 then
                local up_p = pad_pressed("DPAD_UP")
                local dn_p = pad_pressed("DPAD_DOWN")
                if up_p or dn_p then
                    local presets = V2.HELI_ALT_PRESETS
                    local cur_i = 2
                    local best_d = 9999.0
                    for i = 1, #presets do
                        local d = math.abs(presets[i] - (tonumber(cfg.heli_alt) or 80.0))
                        if d < best_d then best_d = d; cur_i = i end
                    end
                    local nxt_i = clamp(cur_i + (if up_p then 1 else -1), 1, #presets)
                    cfg.heli_alt = presets[nxt_i]
                    save_cfg()
                    if state.auto == 2 and not (state :: any).air_landing then
                        ap_pace_changed = true
                    end
                    emit_toast(string.format("%d m", cfg.heli_alt), if cfg.language == "es" then "Altura de crucero" else "Heli cruise altitude", "blue", 1500.0, false)
                end
            end
        end
        -- Boat dock button: holding X (>= 0.45 s) while Boat mode is engaged cancels autopilot cleanly.
        if state.kind == 3 and state.auto == 2 and pad_down("X") then
            local st_bx: any = state
            st_bx.boat_x_hold_ms = (st_bx.boat_x_hold_ms or 0.0) + step_dt * 1000.0
            if st_bx.boat_x_hold_ms >= 450.0 then
                st_bx.boat_x_hold_ms = 0.0
                ask = 2
                vise.log("fsd: boat dock button (X hold) -> off")
            end
        else
            (state :: any).boat_x_hold_ms = 0.0
        end
        if cfg.kb_start_vk > 0 and vk_just_pressed(cfg.kb_start_vk) then
            cycle_autodrive(1)
        end
    end

    if not vise.native.available() then
        emit_hud_state(false)
        return
    end
    drive(step_dt)
    ui_update_visuals()
    emit_hud_state(false)
end)


-- ---- Coil FSD Tesla-style UI rendered on VISE's safe DX12 ImGui overlay (zero extra D3D12 hooks) ---------
local fsd_ui_mod = require("fsd_ui")
local fsd_ui = fsd_ui_mod.init({
    cfg = cfg,
    state = state,
    clamp = clamp,
    is_finite = is_finite,
    emit_event = emit_event,
    emit_toast = emit_toast,
    gps_event_active = gps_event_active,
    gps_event_fresh = gps_event_fresh,
    radar_fresh = radar_fresh,
    read_gps_slot_point = read_gps_slot_point,
    rnum = rnum,
    save_cfg = save_cfg,
    set_ap_blinker = set_ap_blinker,
    try_call = try_call,
    get_ap_blinker = function() return ap_blinker end,
    get_ap_gps_slot = function() return ap_gps_slot end,
    get_ap_overtake_dir = function() return ap_overtake_dir end,
    get_ap_radar = function() return ap_radar end,
    get_ap_wp_x = function() return ap_wp_x end,
    get_ap_wp_y = function() return ap_wp_y end,
    get_game_paused = function() return game_paused end,
    get_now_ms = function() return now_ms end,
    get_ui_last_dest_left_m = function() return ui_last_dest_left_m end,
    get_ui_last_gap_m = function() return ui_last_gap_m end,
    get_ui_last_limit_kmh = function() return ui_last_limit_kmh end,
    get_ui_last_speed_kmh = function() return ui_last_speed_kmh end,
    get_ui_status_id = function() return ui_status_id end,
    get_ui_toast_color = function() return ui_toast_color end,
    get_ui_toast_sub = function() return ui_toast_sub end,
    get_ui_toast_until_ms = function() return ui_toast_until_ms end,
    get_ap_pace_changed = function() return ap_pace_changed end,
    set_ap_pace_changed = function(v) ap_pace_changed = v end,
    get_ap_speed_mode = function() return ap_speed_mode end,
    set_ap_speed_mode = function(v) ap_speed_mode = v end,
    get_ask = function() return ask end,
    set_ask = function(v) ask = v end,
    get_ui_panel_open = function() return ui_panel_open end,
    set_ui_panel_open = function(v) ui_panel_open = v end,
    get_ui_toast_title = function() return ui_toast_title end,
    set_ui_toast_title = function(v) ui_toast_title = v end,
    get_alt_m = function() return (state :: any).alt_m end,
    get_hdg_deg = function() return (state :: any).hdg_deg end,
    get_wp_active = function() return (state :: any).wp_active end,
})
ui_poll_panel_keys = fsd_ui.poll_panel_keys
ui_update_visuals = fsd_ui.update_visuals


vise.on_unload(function()
    emit_event("fsd:cmd", { cmd = "panel_state", open = false })
    if type(fsd_ui.release_controls) == "function" then pcall(fsd_ui.release_controls) end
    V2.car_save_profiles(true)
    V2.esc_reset()
    if vise.native.available() and state.car ~= nil then
        if ap_steer_bias_active then
            pcall(vise.native.call, "VEHICLE::SET_VEHICLE_STEER_BIAS", "h,f32->", state.car, 0.0)
            ap_steer_bias_active = false
        end
        if ap_blinker ~= 0 then
            pcall(vise.native.call, "VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", state.car, LIGHT_HASH_HAZARD, false, 0, 0)
            pcall(vise.native.call, "VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", state.car, LIGHT_HASH_INDICATOR_LEFT, false, 0, 0)
            pcall(vise.native.call, "VEHICLE::_SET_LIGHTS_STATE", "h,u32,b,i32,i32->", state.car, LIGHT_HASH_INDICATOR_RIGHT, false, 0, 0)
            ap_blinker = 0
        end
        if state.auto ~= 0 then
            pcall(vise.native.call, "TASK::_REQUEST_AUTOPILOT_DRIVE_FLAG", "h,b->", state.car, false)
            pcall(vise.native.call, "VEHICLE::_SET_AUTOPILOT_ACTIVE", "h,b->", state.car, false)
            local ok_me, me = pcall(vise.native.call, "PLAYER::PLAYER_PED_ID", "->h")
            if ok_me and vise.native.handle_valid(me) then
                pcall(vise.native.call, "TASK::CLEAR_PED_TASKS", "h,b->", me, true)
            end
        end
        if state.powered then
            pcall(vise.native.call, "VEHICLE::SET_VEHICLE_CHEAT_POWER_INCREASE", "h,f32->", state.car, 1.0)
        end
    end
    state.car = nil
    state.powered = false
    if type((state :: any)._clear_blips) == "function" then pcall((state :: any)._clear_blips) end
    state.auto = 0
    vise.log("fsd: unloaded")
end)
