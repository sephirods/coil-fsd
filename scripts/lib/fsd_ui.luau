-- Coil FSD UI module (scripts/lib/fsd_ui.luau) — v2.4.1
-- Split out from scripts/fsd.luau to stay well under VISE's 256 KB watcher limit
-- and Luau's 200-local register limit. Zero D3D12/DXGI hooks — renders via VISE's DX12 ImGui HUD.
-- Credits: Coil FSD (sephirods, MIT); v2.0.0 aircraft UX concepts adapted from
-- Polaris / EraSoftware/AutoDriveUnlocked (MIT). See CREDITS.md.
local M = {}

function M.init(B: any)
local ui_tab = 1 -- 1=Driving, 2=Controls, 3=Display
local ui_sel = 1 -- selected row within active tab (for keyboard & controller nav)
local ui_pad_prev: { [string]: boolean } = {}
local ui_rebind: string? = nil -- "menu_vk" | "kb_start_vk" | "kb_cancel_gas_vk" | "kb_cancel_brake_vk"
local ui_scroll = 0.0
local ui_gps_curve: { { fwd: number, lat: number } } = {}
local ui_curve_f: { number } = { 0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 60, 64, 68, 72, 76 }
local ui_curve_l: { number } = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
local ui_vis_next_ms = 0.0
local ui_blips: { { id: number, role: number } } = {}
local ui_leaving_blips: { [number]: boolean } = {}
local ui_blip_rm_buf = buffer.create(8)
local ui_blip_style_logged = false
local BLIP_STYLE_DOT = 0x811F9939 -- person-dot style (minimap/pause-map ONLY, zero 3D world pins)
local BLIP_MOD_RED = 0x291894AD
local BLIP_MOD_BLUE = 0x2262B668
local COLOR_WHITE = 0x41DD2EAF
local COLOR_RED = 0x333FC632
local COLOR_YELLOW = 0x96085F9C

local function ui_try_remove_blip(id: number): boolean
    if id == 0 or not vise.native.available() then return true end
    buffer.writeu32(ui_blip_rm_buf, 0, id)
    buffer.writeu32(ui_blip_rm_buf, 4, 0)
    local ok = pcall(vise.native.call, "MAP::REMOVE_BLIP", "buf->", ui_blip_rm_buf)
    return ok and buffer.readu32(ui_blip_rm_buf, 0) == 0
end

local function ui_remove_blip_id(id: number)
    if id == 0 then return end
    if not ui_try_remove_blip(id) then
        ui_leaving_blips[id] = true
    end
end

local function ui_retry_leaving_blips()
    if not vise.native.available() then return end
    for id, _ in pairs(ui_leaving_blips) do
        if ui_try_remove_blip(id) then
            ui_leaving_blips[id] = nil
        else
            local ok_e, ex = pcall(vise.native.call, "MAP::DOES_BLIP_EXIST", "i32->b", id)
            local ok_c, bx, by, bz = pcall(vise.native.call, "MAP::GET_BLIP_COORDS", "i32->v3", id)
            if ok_e and ex == false and ok_c and bx == 0 and by == 0 and bz == 0 then
                ui_leaving_blips[id] = nil
            end
        end
    end
end

local function ui_clear_blips()
    for _, entry in ipairs(ui_blips) do
        ui_remove_blip_id(entry.id)
    end
    table.clear(ui_blips)
end
(B.state :: any)._clear_blips = ui_clear_blips

local function ui_apply_blip_role(id: number, role: number)
    -- role: 0 = normal, 1 = lead, 2 = oncoming
    if role == 2 then
        pcall(vise.native.call, "MAP::BLIP_REMOVE_MODIFIER", "i32,u32->b", id, BLIP_MOD_BLUE)
        pcall(vise.native.call, "MAP::BLIP_ADD_MODIFIER", "i32,u32->b", id, BLIP_MOD_RED)
        pcall(vise.native.call, "MAP::_BLIP_OVERRIDE_COLOUR", "i32,b,u32->b", id, true, COLOR_RED)
        pcall(vise.native.call, "HUD::SET_BLIP_SCALE", "i32,f32->b", id, 0.82)
    elseif role == 1 then
        pcall(vise.native.call, "MAP::BLIP_REMOVE_MODIFIER", "i32,u32->b", id, BLIP_MOD_RED)
        local ok_m, added = pcall(vise.native.call, "MAP::BLIP_ADD_MODIFIER", "i32,u32->b", id, BLIP_MOD_BLUE)
        if ok_m and added == true then
            pcall(vise.native.call, "MAP::_BLIP_OVERRIDE_COLOUR", "i32,b,u32->b", id, false, 0)
        else
            pcall(vise.native.call, "MAP::_BLIP_OVERRIDE_COLOUR", "i32,b,u32->b", id, true, COLOR_YELLOW)
        end
        pcall(vise.native.call, "HUD::SET_BLIP_SCALE", "i32,f32->b", id, 0.88)
    else
        pcall(vise.native.call, "MAP::BLIP_REMOVE_MODIFIER", "i32,u32->b", id, BLIP_MOD_RED)
        pcall(vise.native.call, "MAP::BLIP_REMOVE_MODIFIER", "i32,u32->b", id, BLIP_MOD_BLUE)
        pcall(vise.native.call, "MAP::_BLIP_OVERRIDE_COLOUR", "i32,b,u32->b", id, true, COLOR_WHITE)
        pcall(vise.native.call, "HUD::SET_BLIP_SCALE", "i32,f32->b", id, 0.62)
    end
end

local function ui_sample_gps_curve(px: number, py: number, fx: number, fy: number)
    table.clear(ui_gps_curve)
    if not B.cfg.gps_curves then return end
    local st: any = B.state
    -- Fast path: direct ordered ego-local polyline from fsd:gps (NO sorting by fwd, preserves hairpins!).
    if B.gps_event_active() then
        local pts = st.gps.pts
        if type(pts) == "table" then
            for _, pt in ipairs(pts) do
                if type(pt) == "table" and #pt >= 2 then
                    local pf = tonumber(pt[1]) or 0.0
                    local pl = tonumber(pt[2]) or 0.0
                    if B.is_finite(pf) and B.is_finite(pl) then
                        table.insert(ui_gps_curve, { fwd = B.clamp(pf, -20.0, 90.0), lat = B.clamp(pl, -80.0, 80.0) })
                    end
                end
            end
        end
        return
    end
    -- Fallback strictly restricted to Slots 0 and 1 with world-bounds check.
    if B.gps_event_fresh() then return end
    local slot_found = -1
    local raw_count = 0
    if B.get_ap_gps_slot() == 0 or B.get_ap_gps_slot() == 1 then
        local ok_h, has = B.try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", B.get_ap_gps_slot())
        if ok_h and has == true then
            local ok_c, cnt = B.try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", B.get_ap_gps_slot())
            if ok_c and B.is_finite(cnt) and cnt > 2 then
                slot_found = B.get_ap_gps_slot()
                raw_count = math.min(math.floor(cnt), 2559)
            end
        end
    end
    if slot_found < 0 then
        for slot = 0, 1 do
            local ok_h, has = B.try_call("PATH::_HAS_ROUTE_IN_GPS_SLOT", "i32->b", slot)
            if ok_h and has == true then
                local ok_c, cnt = B.try_call("PATH::_GET_POINTS_COUNT_OF_ROUTE_IN_GPS_SLOT", "i32->i32", slot)
                if ok_c and B.is_finite(cnt) and cnt > 2 then
                    slot_found = slot
                    raw_count = math.min(math.floor(cnt), 2559)
                    break
                end
            end
        end
    end
    if slot_found < 0 or raw_count < 3 then return end
    local coarse = if raw_count > 120 then 8 elseif raw_count > 60 then 4 else 1
    local approx_i = 0
    local approx_d2 = math.huge
    for i = 0, raw_count - 1, coarse do
        local ok_p, rx, ry = B.read_gps_slot_point(slot_found, i)
        if ok_p then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if d2 < approx_d2 then approx_d2 = d2; approx_i = i end
        end
    end
    local near_i = approx_i
    local best_d2 = approx_d2
    for i = math.max(0, approx_i - coarse - 2), math.min(raw_count - 1, approx_i + coarse + 2) do
        local ok_p, rx, ry = B.read_gps_slot_point(slot_found, i)
        if ok_p then
            local d2 = (rx - px) * (rx - px) + (ry - py) * (ry - py)
            if d2 < best_d2 then best_d2 = d2; near_i = i end
        end
    end
    local step = 1
    local lim_i = raw_count - 1
    if B.get_ap_wp_x() ~= nil and B.get_ap_wp_y() ~= nil then
        local ok0, x0, y0 = B.read_gps_slot_point(slot_found, 0)
        local okN, xN, yN = B.read_gps_slot_point(slot_found, raw_count - 1)
        if ok0 and okN then
            local d0 = (x0 - B.get_ap_wp_x()) * (x0 - B.get_ap_wp_x()) + (y0 - B.get_ap_wp_y()) * (y0 - B.get_ap_wp_y())
            local dN = (xN - B.get_ap_wp_x()) * (xN - B.get_ap_wp_x()) + (yN - B.get_ap_wp_y()) * (yN - B.get_ap_wp_y())
            if d0 < dN then step = -1; lim_i = 0 end
        end
    end
    local rrx, rry = fy, -fx
    local cur = near_i
    while ((step == 1 and cur <= lim_i) or (step == -1 and cur >= lim_i)) and #ui_gps_curve < 24 do
        local ok_p, wx, wy = B.read_gps_slot_point(slot_found, cur)
        if ok_p then
            local dx, dy = wx - px, wy - py
            local fwd = dx * fx + dy * fy
            local lat = dx * rrx + dy * rry
            if fwd >= -2.0 and fwd <= 80.0 then
                table.insert(ui_gps_curve, { fwd = fwd, lat = B.clamp(lat, -80.0, 80.0) })
            elseif fwd > 80.0 then
                table.insert(ui_gps_curve, { fwd = 80.0, lat = B.clamp(lat, -80.0, 80.0) })
                break
            end
        end
        cur += step
    end
end

local function ui_update_minimap_dots(px: number, py: number, pz: number, fx: number, fy: number)
    if not B.cfg.minimap_dots or not B.radar_fresh() or B.get_ap_radar() == nil or type(B.get_ap_radar().cars) ~= "table" then
        if #ui_blips > 0 then ui_clear_blips() end
        return
    end
    local rrx, rry = fy, -fx
    local used = 0
    for _, c in ipairs(B.get_ap_radar().cars) do
        if type(c) == "table" and #c >= 6 and used < 16 then
            local fwd, lat = tonumber(c[1]) or 0, tonumber(c[2]) or 0
            local dir, lead = tonumber(c[4]) or 0, tonumber(c[5]) or 0
            local wx = px + fx * fwd + rrx * lat
            local wy = py + fy * fwd + rry * lat
            local role = if dir == -1 then 2 elseif lead == 1 then 1 else 0
            used += 1
            local slot = ui_blips[used]
            local need_create = (slot == nil)
            if slot ~= nil then
                local ok_m, moved = pcall(vise.native.call, "MAP::SET_BLIP_COORDS", "i32,v3->b", slot.id, wx, wy, pz)
                if not ok_m or moved ~= true then
                    ui_remove_blip_id(slot.id)
                    need_create = true
                elseif slot.role ~= role then
                    ui_apply_blip_role(slot.id, role)
                    slot.role = role
                end
            end
            if need_create then
                local ok_b, id = pcall(vise.native.call, "MAP::BLIP_ADD_FOR_COORDS", "u32,v3->i32", BLIP_STYLE_DOT, wx, wy, pz)
                if ok_b and type(id) == "number" and id ~= 0 then
                    if not ui_blip_style_logged then
                        ui_blip_style_logged = true
                        vise.log("fsd: minimap dot style=person_dot_0x811F9939 id=" .. tostring(id))
                    end
                    ui_apply_blip_role(id, role)
                    ui_blips[used] = { id = id, role = role }
                else
                    used -= 1
                end
            end
        end
    end
    while #ui_blips > used do
        local tail = table.remove(ui_blips)
        if tail ~= nil then ui_remove_blip_id(tail.id) end
    end
end

local function curve_raw_at_s(s_m: number, arc_s: { number }, pts_f: { number }, pts_l: { number }, n: number): (number, number)
    if n < 2 then return s_m, 0.0 end
    if s_m <= 0.0 then return pts_f[1], pts_l[1] end
    for i = 1, n - 1 do
        if s_m <= arc_s[i + 1] then
            local span = arc_s[i + 1] - arc_s[i]
            local t = if span > 0.01 then (s_m - arc_s[i]) / span else 0.0
            return pts_f[i] + (pts_f[i + 1] - pts_f[i]) * t, pts_l[i] + (pts_l[i + 1] - pts_l[i]) * t
        end
    end
    local total = arc_s[n]
    local df = pts_f[n] - pts_f[n - 1]
    local dl = pts_l[n] - pts_l[n - 1]
    local seg = math.sqrt(df * df + dl * dl)
    if seg > 0.01 then
        local extra = s_m - total
        return pts_f[n] + (df / seg) * extra, pts_l[n] + (dl / seg) * extra
    end
    return pts_f[n], pts_l[n]
end

local function ui_smooth_curve_bins(dt: number)
    local a = B.clamp(dt * 12.0, 0.10, 0.48)
    local has_c = B.cfg.gps_curves and #ui_gps_curve >= 2
    local pts_f: { number } = {}
    local pts_l: { number } = {}
    local arc_s: { number } = {}
    local n = 0
    if has_c then
        local p1 = ui_gps_curve[1]
        if p1.fwd > 0.6 and math.abs(p1.lat) < 1.1 then
            n = 1
            pts_f[1], pts_l[1], arc_s[1] = 0.0, 0.0, 0.0
        end
        for _, pt in ipairs(ui_gps_curve) do
            if pt.fwd >= -1.0 or n > 0 then
                if n == 0 then
                    n = 1
                    pts_f[1], pts_l[1], arc_s[1] = pt.fwd, pt.lat, 0.0
                else
                    local df = pt.fwd - pts_f[n]
                    local dl = pt.lat - pts_l[n]
                    local seg = math.sqrt(df * df + dl * dl)
                    if seg >= 0.25 then
                        n += 1
                        pts_f[n], pts_l[n], arc_s[n] = pt.fwd, pt.lat, arc_s[n - 1] + seg
                    end
                end
            end
        end
    end
    for i = 1, 20 do
        local s_m = (i - 1) * 4.0
        local tf, tl = s_m, 0.0
        if n >= 2 then
            tf, tl = curve_raw_at_s(s_m, arc_s, pts_f, pts_l, n)
        end
        ui_curve_f[i] += (tf - ui_curve_f[i]) * a
        ui_curve_l[i] += (tl - ui_curve_l[i]) * a
    end
end

local function curve_frame_at(s_m: number): (number, number, number, number)
    local pos = B.clamp(s_m / 4.0, 0.0, 18.999) + 1.0
    local i = math.floor(pos)
    local t = pos - i
    local cf = ui_curve_f[i] + (ui_curve_f[i + 1] - ui_curve_f[i]) * t
    local cl = ui_curve_l[i] + (ui_curve_l[i + 1] - ui_curve_l[i]) * t
    local i0 = math.max(1, i - 1)
    local i1 = math.min(20, i + 2)
    local df = ui_curve_f[i1] - ui_curve_f[i0]
    local dl = ui_curve_l[i1] - ui_curve_l[i0]
    local mag = math.sqrt(df * df + dl * dl)
    if mag < 0.05 then
        return cf, cl, 0.0, 1.0
    end
    -- Unit right-hand perpendicular normal in (fwd, lat): rotate tangent (df, dl) clockwise -> (-dl, df).
    return cf, cl, -dl / mag, df / mag
end

local ui_update_visuals = function()
    if B.get_now_ms() < ui_vis_next_ms then return end
    ui_vis_next_ms = B.get_now_ms() + 85.0 -- ~12 Hz (safe outside render loop)
    ui_retry_leaving_blips()
    local veh = B.state.car
    if veh == nil then
        table.clear(ui_gps_curve)
        if #ui_blips > 0 then ui_clear_blips() end
        return
    end
    local ok_p, px, py, pz = B.try_call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", veh, true)
    local ok_f, fx, fy = B.try_call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", veh)
    if not ok_p or not ok_f or not B.is_finite(px) or not B.is_finite(py) or not B.is_finite(pz) or not B.is_finite(fx) or not B.is_finite(fy) then
        return
    end
    local fl = math.sqrt(fx * fx + fy * fy)
    if fl < 0.05 then return end
    fx, fy = fx / fl, fy / fl
    if B.state.kind ~= 4 and B.state.kind ~= 5 and B.cfg.widget_enabled and (B.state.auto == 2 or (B.cfg.widget_always and B.state.car ~= nil) or B.get_ui_panel_open()) then
        ui_sample_gps_curve(px, py, fx, fy)
    end
    ui_update_minimap_dots(px, py, pz, fx, fy)
end
local ui_mouse_x, ui_mouse_y = -1.0, -1.0
local ui_mouse_down, ui_mouse_click = false, false
local ui_client_w, ui_client_h = 0.0, 0.0
local ui_dragging = false
local ui_drag_ox, ui_drag_oy = 0.0, 0.0
local ui_panel_x, ui_panel_y = -1.0, 74.0
local ui_panel_drag = false
local ui_pdrag_ox, ui_pdrag_oy = 0.0, 0.0
local ui_key_prev: { [number]: boolean } = {}
local ui_last_hud_ms = 0.0

local function ui_set_panel_open(open: boolean)
    B.set_ui_panel_open(open)
    if not open then
        ui_rebind = nil
        ui_dragging = false
        ui_panel_drag = false
    end
    B.emit_event("fsd:cmd", { cmd = "panel_state", open = open })
end

if vise.events ~= nil and type(vise.events.on) == "function" then
    vise.events.on("fsd:mouse", function(p: any)
        if type(p) == "table" then
            ui_mouse_x = tonumber(p.x) or -1.0
            ui_mouse_y = tonumber(p.y) or -1.0
            ui_mouse_down = p.down == true
            if p.click == true then
                ui_mouse_click = true
            end
            ui_client_w = tonumber(p.cw) or 0.0
            ui_client_h = tonumber(p.ch) or 0.0
        end
    end)
end

local VK_NAMES: { [number]: string } = {
    [0] = "None", [0x08] = "Backspace", [0x09] = "Tab", [0x0D] = "Enter", [0x13] = "Pause",
    [0x20] = "Space", [0x21] = "Page Up", [0x22] = "Page Down", [0x23] = "End", [0x24] = "Home",
    [0x2D] = "Insert", [0x2E] = "Delete", [0x91] = "Scroll Lock",
    [0x60] = "Num 0", [0x61] = "Numpad 1", [0x62] = "Numpad 2", [0x63] = "Num 3", [0x64] = "Num 4",
    [0x65] = "Num 5", [0x66] = "Num 6", [0x67] = "Num 7", [0x68] = "Num 8", [0x69] = "Num 9",
    [0x6A] = "Num *", [0x6B] = "Num +", [0x6D] = "Num -", [0x6E] = "Num .", [0x6F] = "Num /",
    [0x70] = "F1", [0x71] = "F2", [0x72] = "F3", [0x73] = "F4", [0x74] = "F5", [0x75] = "F6",
    [0x76] = "F7", [0x77] = "F8", [0x78] = "F9", [0x79] = "F10", [0x7A] = "F11", [0x7B] = "F12",
}
local function vk_label(vk: number): string
    local named = VK_NAMES[vk]
    if named ~= nil then return named end
    if (vk >= 0x41 and vk <= 0x5A) or (vk >= 0x30 and vk <= 0x39) then
        return string.char(vk)
    end
    return string.format("0x%02X", vk)
end

local function ui_vk_edge(vk: number): boolean
    if vise.input == nil or vise.input.is_key_down == nil then return false end
    local ok, down = pcall(vise.input.is_key_down, vk)
    local is_d = ok and down == true
    local was_d = ui_key_prev[vk] == true
    ui_key_prev[vk] = is_d
    return is_d and not was_d
end

local function ui_pad_edge(btn_name: string): boolean
    if vise.input == nil or vise.input.pad_is_down == nil then return false end
    local ok, down = pcall(vise.input.pad_is_down, btn_name)
    local is_d = ok and down == true
    local was_d = ui_pad_prev[btn_name] == true
    ui_pad_prev[btn_name] = is_d
    return is_d and not was_d
end

-- Exact GTA VI 1.0.2.1 control hashes blocked while F1 panel is open (from VISE ui_kit_game.luau).
local UI_BLOCK_ACTIONS: { number } = {
    0x4CF871D0, 0x0F39B3D4, 0x972F8D1E, 0xE8342FF2, 0x580C4473, 0xF1301666, 0xAC4BD4F1,
    0xD9D0E1C0, 0x8FFC75D6, 0xCEFD9220, 0x07CE1E61, 0xF84FA74F, 0xB2F377E8, 0xE30CD707,
    0xDE794E3E, 0xDB096B85, 0x06052D11, 0x7DCA9C75, 0xB73BCA77, 0xF19BE385, 0x9469BE68,
    0xCEE12B50, 0xD0842EDF, 0xF78D7337, 0x7F8D09B8, 0x9959A6F0, 0xF8982F00,
    0xF63A17F9, 0x26A18F47, 0x09A92B8B, 0xF6BB7378, 0x424BD2D2,
    0xFEFAB9B4, 0x63A0D258, 0x65D24C98, 0x22E0F7E7, 0x9785CE13, 0x889A626F,
    0x4D8FB4C1, 0xFDA83190,
}
local ui_block_until_ms = 0.0
local ui_player_ctrl_suppressed = false

local function ui_release_game_controls()
    if not ui_player_ctrl_suppressed then return end
    if vise.native.available() then
        B.try_call("PLAYER::SET_PLAYER_CONTROL", "i32,b,i32->", 0, true, 0)
    end
    ui_player_ctrl_suppressed = false
end

local function ui_block_game_controls()
    if not vise.native.available() then return end
    if B.try_call("PLAYER::SET_PLAYER_CONTROL", "i32,b,i32->", 0, false, 0) then
        ui_player_ctrl_suppressed = true
    end
    for _, h in ipairs(UI_BLOCK_ACTIONS) do
        B.try_call("PAD::DISABLE_CONTROL_ACTION", "i32,u32,b->", 0, h, false)
    end
end

local function ui_prime_rebind()
    if vise.input == nil or vise.input.is_key_down == nil then return end
    for vk = 0x08, 0x91 do
        local ok, down = pcall(vise.input.is_key_down, vk)
        ui_key_prev[vk] = ok and down == true
    end
end

local function ui_tab_row_count(tab: number): number
    if tab == 1 then return 7
    elseif tab == 2 then return 9
    end
    return 12
end

local function ui_cycle_str_dir(cur: string, list: { string }, dir: number): string
    for i = 1, #list do
        if list[i] == cur then
            local n = ((i - 1 + dir) % #list) + 1
            return list[n]
        end
    end
    return list[1]
end

local function ui_activate_row(tab: number, row: number, dir: number)
    -- dir: 0 = Enter/A press, +1 = Right, -1 = Left
    local es = B.cfg.language == "es"
    if tab == 1 then
        if row == 1 then
            B.cfg.on = not B.cfg.on
            if not B.cfg.on and B.state.auto ~= 0 then B.set_ask(2) end
            B.save_cfg()
        elseif row == 2 then
            local step = if dir == 0 then 1 else dir
            local nm
            if B.state.kind == 3 then
                local cur_b = math.min(B.get_ap_speed_mode(), 3)
                nm = ((cur_b - 1 + step) % 3) + 1
            else
                nm = ((B.get_ap_speed_mode() - 1 + step) % 4) + 1
            end
            B.cfg.default_mode = nm
            B.set_ap_speed_mode(nm)
            if B.state.auto == 2 then B.set_ap_pace_changed(true) end
            B.save_cfg()
        elseif row == 3 then
            B.cfg.overtake = not B.cfg.overtake; B.save_cfg()
        elseif row == 4 then
            B.cfg.antidrift = not B.cfg.antidrift; B.save_cfg()
        elseif row == 5 then
            B.cfg.blinkers = not B.cfg.blinkers
            if not B.cfg.blinkers and B.get_ap_blinker() ~= 0 and B.state.car ~= nil then B.set_ap_blinker(B.state.car, 0) end
            B.save_cfg()
        elseif row == 6 then
            B.cfg.notifications = not B.cfg.notifications; B.save_cfg()
        elseif row == 7 and dir == 0 and B.cfg.on then
            B.set_ap_speed_mode(B.clamp(B.cfg.default_mode, 1, 4))
            B.set_ask(2)
        end
    elseif tab == 2 then
        local mods = { "LB", "RB", "L3", "R3", "NONE" }
        local btns = { "DPAD_LEFT", "DPAD_RIGHT", "DPAD_UP", "DPAD_DOWN", "X", "Y" }
        local trigs = { "LT", "RT", "LB", "RB" }
        local step = if dir == 0 then 1 else dir
        if row == 1 and dir == 0 then ui_rebind = "menu_vk"; ui_prime_rebind()
        elseif row == 2 and dir == 0 then ui_rebind = "kb_start_vk"; ui_prime_rebind()
        elseif row == 3 and dir == 0 then ui_rebind = "kb_cancel_gas_vk"; ui_prime_rebind()
        elseif row == 4 and dir == 0 then ui_rebind = "kb_cancel_brake_vk"; ui_prime_rebind()
        elseif row == 5 then B.cfg.pad_mod = ui_cycle_str_dir(B.cfg.pad_mod, mods, step); B.save_cfg()
        elseif row == 6 then B.cfg.pad_prev = ui_cycle_str_dir(B.cfg.pad_prev, btns, step); B.save_cfg()
        elseif row == 7 then B.cfg.pad_next = ui_cycle_str_dir(B.cfg.pad_next, btns, step); B.save_cfg()
        elseif row == 8 then B.cfg.pad_cancel_brake = ui_cycle_str_dir(B.cfg.pad_cancel_brake, trigs, step); B.save_cfg()
        elseif row == 9 then B.cfg.pad_cancel_gas = ui_cycle_str_dir(B.cfg.pad_cancel_gas, trigs, step); B.save_cfg()
        end
    else
        if row == 1 then
            B.cfg.language = if B.cfg.language == "en" then "es" else "en"
            B.save_cfg()
        elseif row == 2 then
            local units_list = { "auto", "metric", "imperial" }
            local step = if dir == 0 then 1 else dir
            B.cfg.units = ui_cycle_str_dir(B.cfg.units or "auto", units_list, step)
            B.save_cfg()
        elseif row == 3 then
            B.cfg.widget_enabled = not B.cfg.widget_enabled; B.save_cfg()
        elseif row == 4 then
            B.cfg.widget_always = not B.cfg.widget_always; B.save_cfg()
        elseif row == 5 then
            B.cfg.gps_curves = not B.cfg.gps_curves; B.save_cfg()
        elseif row == 6 then
            B.cfg.minimap_dots = not B.cfg.minimap_dots
            if not B.cfg.minimap_dots then ui_clear_blips() end
            B.save_cfg()
        elseif row == 7 then
            local step = if dir == 0 then 0.05 else (dir * 0.05)
            B.cfg.widget_scale = B.clamp(B.cfg.widget_scale + step, 0.75, 1.25); B.save_cfg()
        elseif row == 8 then
            local step = if dir == 0 then 0.05 else (dir * 0.05)
            B.cfg.glass_alpha = B.clamp(B.cfg.glass_alpha + step, 0.55, 0.98); B.save_cfg()
        elseif row == 9 then
            if dir == 0 then B.cfg.widget_x = -1.0 else B.cfg.widget_x = B.clamp((if B.cfg.widget_x < 0 then 1636.0 else B.cfg.widget_x) + dir * 24.0, 8.0, 1800.0) end
            B.save_cfg()
        elseif row == 10 then
            if dir == 0 then B.cfg.widget_y = -1.0 else B.cfg.widget_y = B.clamp((if B.cfg.widget_y < 0 then 700.0 else B.cfg.widget_y) + dir * 24.0, 8.0, 1000.0) end
            B.save_cfg()
        elseif row == 11 and dir == 0 then
            B.emit_toast(if es then "FSD activo" else "FSD engaged", if es then "Vista previa Coil FSD" else "Coil FSD alert preview", "blue", 2600.0, true)
        elseif row == 12 then
            B.cfg.debug_log = not B.cfg.debug_log; B.save_cfg()
        end
    end
end

local ui_poll_panel_keys = function()
    if vise.input == nil then return end
    if ui_rebind ~= nil then
        ui_block_game_controls()
        if ui_vk_edge(0x1B) or ui_pad_edge("B") then
            ui_rebind = nil
            return
        end
        for vk = 0x20, 0x91 do
            if vk ~= 0x1B and ui_vk_edge(vk) then
                local k = ui_rebind :: string
                if k == "menu_vk" then B.cfg.menu_vk = vk
                elseif k == "kb_start_vk" then B.cfg.kb_start_vk = vk
                elseif k == "kb_cancel_gas_vk" then B.cfg.kb_cancel_gas_vk = vk
                elseif k == "kb_cancel_brake_vk" then B.cfg.kb_cancel_brake_vk = vk
                end
                B.save_cfg()
                ui_rebind = nil
                return
            end
        end
        return
    end

    if ui_vk_edge(B.cfg.menu_vk) then
        if B.get_ui_panel_open() then ui_block_until_ms = B.get_now_ms() + 250.0 end
        ui_set_panel_open(not B.get_ui_panel_open())
        return
    end
    if not B.get_ui_panel_open() then
        if B.get_game_paused() then
            ui_block_until_ms = 0.0
            ui_release_game_controls()
        elseif B.get_now_ms() < ui_block_until_ms then
            ui_block_game_controls()
        else
            ui_release_game_controls()
        end
        -- Keep pad edges primed while panel is closed so opening never fires a stale press.
        ui_pad_edge("DPAD_UP"); ui_pad_edge("DPAD_DOWN"); ui_pad_edge("DPAD_LEFT"); ui_pad_edge("DPAD_RIGHT")
        ui_pad_edge("LB"); ui_pad_edge("RB"); ui_pad_edge("A"); ui_pad_edge("B")
        return
    end

    ui_block_game_controls()

    -- Panel open: full keyboard & controller navigation!
    if ui_vk_edge(0x1B) or ui_pad_edge("B") then
        ui_block_until_ms = B.get_now_ms() + 250.0
        ui_set_panel_open(false)
        return
    end
    if ui_vk_edge(0x09) or ui_vk_edge(0x45) or ui_pad_edge("RB") then -- Tab / E / RB
        ui_tab = (ui_tab % 3) + 1
        ui_sel = 1
        return
    end
    if ui_vk_edge(0x51) or ui_pad_edge("LB") then -- Q / LB
        ui_tab = ((ui_tab - 2) % 3) + 1
        ui_sel = 1
        return
    end
    local max_rows = ui_tab_row_count(ui_tab)
    if ui_vk_edge(0x26) or ui_pad_edge("DPAD_UP") then -- Up
        ui_sel = if ui_sel > 1 then ui_sel - 1 else max_rows
    elseif ui_vk_edge(0x28) or ui_pad_edge("DPAD_DOWN") then -- Down
        ui_sel = if ui_sel < max_rows then ui_sel + 1 else 1
    elseif ui_vk_edge(0x25) or ui_pad_edge("DPAD_LEFT") then -- Left
        ui_activate_row(ui_tab, ui_sel, -1)
    elseif ui_vk_edge(0x27) or ui_pad_edge("DPAD_RIGHT") then -- Right
        ui_activate_row(ui_tab, ui_sel, 1)
    elseif ui_vk_edge(0x0D) or ui_pad_edge("A") then -- Enter / A
        ui_activate_row(ui_tab, ui_sel, 0)
    end
end

local function bezier_pt(x0, y0, x1, y1, x2, y2, x3, y3, t: number): (number, number)
    local u = 1.0 - t
    local b0 = u * u * u
    local b1 = 3.0 * u * u * t
    local b2 = 3.0 * u * t * t
    local b3 = t * t * t
    return b0 * x0 + b1 * x1 + b2 * x2 + b3 * x3, b0 * y0 + b1 * y1 + b2 * y2 + b3 * y3
end

local function draw_bezier(x0, y0, x1, y1, x2, y2, x3, y3, r, g, b, a, th, segs: number)
    local px, py = x0, y0
    for i = 1, segs do
        local nx, ny = bezier_pt(x0, y0, x1, y1, x2, y2, x3, y3, i / segs)
        vise.ui.draw_line(px, py, nx, ny, r, g, b, a, th)
        px, py = nx, ny
    end
end

local function draw_circle_outline(cx, cy, rad, r, g, b, a, th, segs: number)
    local px, py = cx + rad, cy
    for i = 1, segs do
        local ang = (i / segs) * math.pi * 2.0
        local nx, ny = cx + math.cos(ang) * rad, cy + math.sin(ang) * rad
        vise.ui.draw_line(px, py, nx, ny, r, g, b, a, th)
        px, py = nx, ny
    end
end

local function draw_circle_filled(cx, cy, rad, r, g, b, a)
    vise.ui.draw_rect(cx - rad, cy - rad, rad * 2.0, rad * 2.0, r, g, b, a, rad)
end

local function draw_steering_wheel(cx, cy, rad, rr, rg, rb, sr, sg, sb)
    draw_circle_outline(cx, cy, rad, rr, rg, rb, 1.0, 2.0, 24)
    draw_circle_filled(cx, cy, rad * 0.25, sr, sg, sb, 1.0)
    draw_bezier(
        cx - rad * 0.85, cy - rad * 0.14,
        cx - rad * 0.35, cy - rad * 0.28,
        cx + rad * 0.35, cy - rad * 0.28,
        cx + rad * 0.85, cy - rad * 0.14,
        sr, sg, sb, 0.96, 1.8, 10
    )
    vise.ui.draw_line(cx, cy + rad * 0.22, cx, cy + rad * 0.92, sr, sg, sb, 0.96, 1.8)
end

local function draw_coil_spiral(cx, cy, sz)
    local sx, sy = sz / 24.0, sz / 28.0
    local function p(x, y) return cx + (x - 12.0) * sx, cy + (y - 14.5) * sy end
    local x0, y0 = p(8.5, 3.2);  local x1, y1 = p(14.8, 4.1);  local x2, y2 = p(19.0, 6.6);  local x3, y3 = p(17.6, 9.3)
    local x4, y4 = p(16.3, 11.7); local x5, y5 = p(9.6, 11.5); local x6, y6 = p(6.8, 13.7)
    local x7, y7 = p(4.8, 15.3);  local x8, y8 = p(6.2, 17.6); local x9, y9 = p(11.8, 18.7)
    local x10, y10 = p(16.4, 19.6); local x11, y11 = p(17.4, 21.8); local x12, y12 = p(14.3, 23.8)
    local x13, y13 = p(12.7, 24.8); local x14, y14 = p(10.6, 25.4); local x15, y15 = p(9.2, 25.9)
    draw_bezier(x0, y0, x1, y1, x2, y2, x3, y3, 0.96, 0.97, 0.98, 1.0, 2.5 * sx, 10)
    draw_bezier(x3, y3, x4, y4, x5, y5, x6, y6, 0.96, 0.97, 0.98, 1.0, 2.5 * sx, 10)
    draw_bezier(x6, y6, x7, y7, x8, y8, x9, y9, 0.96, 0.97, 0.98, 1.0, 2.5 * sx, 10)
    draw_bezier(x9, y9, x10, y10, x11, y11, x12, y12, 0.96, 0.97, 0.98, 1.0, 2.4 * sx, 8)
    draw_bezier(x12, y12, x13, y13, x14, y14, x15, y15, 0.96, 0.97, 0.98, 1.0, 2.1 * sx, 6)
    draw_bezier(x0, y0, x1, y1, x2, y2, x3, y3, 0.38, 0.65, 0.98, 0.72, 1.1 * sx, 10)
end

local ui_dpi = 1.0
local ui_txt_k = 1.0

local function ui_draw_text(x, y, txt: string, r, g, b, a)
    local fn = vise.ui.draw_text_px
    if type(fn) == "function" and math.abs(ui_txt_k - 1.0) >= 0.05 then
        local drawn = fn(x, y, txt, 14.0 * ui_txt_k, r, g, b, a, 0, 0)
        if drawn ~= false then
            return
        end
    end
    vise.ui.draw_text(x, y, txt, r, g, b, a)
end

local function ui_measure_text(txt: string): (number, number)
    local fn = vise.ui.measure_text_px
    if type(fn) == "function" and math.abs(ui_txt_k - 1.0) >= 0.05 then
        local w, h = fn(txt, 14.0 * ui_txt_k, 0)
        if B.is_finite(w) and w > 0 then
            return w, if B.is_finite(h) and h > 0 then h else (14.0 * ui_txt_k)
        end
    end
    local w, h = vise.ui.measure_text(txt)
    local fb = #txt * 6.5 * ui_txt_k
    return if B.is_finite(w) and w > 0 then w else fb, if B.is_finite(h) and h > 0 then h else (14.0 * ui_txt_k)
end

local function draw_glass(x, y, w, h, rad, alpha)
    vise.ui.draw_rect(x, y + 6.0 * ui_dpi, w, h, 0.0, 0.0, 0.0, 0.28 * alpha, rad + 2.0 * ui_dpi)
    vise.ui.draw_rect(x, y, w, h, 0.07, 0.082, 0.11, alpha, rad)
    vise.ui.draw_rect_outline(x, y, w, h, 1.0, 1.0, 1.0, 0.10, rad, math.max(1.0, ui_dpi))
end

local function ui_hit(mx, my, x, y, w, h): boolean
    return mx >= x and mx <= x + w and my >= y and my <= y + h
end

local function draw_toggle_pill(x, y, on_val: boolean)
    local k = ui_dpi
    local w, h = 38.0 * k, 21.0 * k
    if on_val then
        vise.ui.draw_rect(x, y, w, h, 0.243, 0.416, 0.882, 1.0, h * 0.5)
        vise.ui.draw_rect_outline(x, y, w, h, 0.376, 0.647, 0.980, 0.58, h * 0.5, math.max(1.0, k))
        draw_circle_filled(x + w - 9.5 * k, y + h * 0.5, 7.5 * k, 1.0, 1.0, 1.0, 1.0)
    else
        vise.ui.draw_rect(x, y, w, h, 1.0, 1.0, 1.0, 0.14, h * 0.5)
        vise.ui.draw_rect_outline(x, y, w, h, 1.0, 1.0, 1.0, 0.09, h * 0.5, math.max(1.0, k))
        draw_circle_filled(x + 9.5 * k, y + h * 0.5, 7.5 * k, 0.87, 0.89, 0.93, 1.0)
    end
end

local function state_rgb(sid: string): (number, number, number)
    if sid == "light" or sid == "overtake" then return 0.96, 0.62, 0.04
    elseif sid == "oncoming" then return 0.94, 0.27, 0.27
    elseif sid == "parking" or sid == "landing" then return 0.13, 0.77, 0.37
    elseif sid == "off" then return 0.39, 0.45, 0.55
    end
    return 0.24, 0.42, 0.88
end

local function draw_text_centered(cx, y, txt: string, r, g, b, a)
    local tw = ui_measure_text(txt)
    ui_draw_text(cx - tw * 0.5, y, txt, r, g, b, a)
end

local ui_metric_cached = true
local ui_metric_next_ms = 0.0
local function ui_use_metric(): boolean
    local u = B.cfg.units
    if u == "metric" then return true
    elseif u == "imperial" then return false
    end
    local now = B.get_now_ms()
    if now >= ui_metric_next_ms then
        ui_metric_next_ms = now + 2000.0
        if vise.native.available() then
            local ok, res = pcall(vise.native.call, "MISC::SHOULD_USE_METRIC_MEASUREMENTS", "->b")
            if ok and type(res) == "boolean" then
                ui_metric_cached = res
            end
        end
    end
    return ui_metric_cached
end

local function fmt_dist_m(d: number): string
    if not ui_use_metric() then
        local mi = d / 1609.344
        if mi >= 0.1 then
            return string.format("%.1f mi", mi)
        end
        local ft = math.max(0.0, d * 3.28084)
        if ft > 100.0 then
            return string.format("%.0f ft", math.floor(ft / 10.0 + 0.5) * 10.0)
        end
        return string.format("%.0f ft", ft)
    end
    if d >= 1000.0 then
        return string.format("%.1f km", d / 1000.0)
    elseif d > 30.0 then
        return string.format("%.0f m", math.floor(d / 5.0 + 0.5) * 5.0)
    end
    return string.format("%.0f m", math.max(0.0, d))
end

local function draw_turn_icon(ix, iy, sz, code: number, side: number)
    local cx, cy = ix + sz * 0.5, iy + sz * 0.5
    local th = math.max(1.6, sz * 0.11)
    local r, g, b = 0.38, 0.65, 0.98
    local sx = if side == 2 then -1.0 elseif side == 1 then 1.0 else 0.0
    if code == 7 then
        -- Arrive target
        draw_circle_outline(cx, cy, sz * 0.34, 0.13, 0.77, 0.37, 1.0, th, 16)
        draw_circle_filled(cx, cy, sz * 0.14, 0.13, 0.77, 0.37, 1.0)
    elseif code == 6 then
        -- U-turn
        local dx = if sx ~= 0 then sx else -1.0
        local x1, x2 = cx - dx * sz * 0.22, cx + dx * sz * 0.22
        vise.ui.draw_line(x1, cy + sz * 0.34, x1, cy - sz * 0.12, r, g, b, 1.0, th)
        vise.ui.draw_line(x1, cy - sz * 0.12, cx, cy - sz * 0.28, r, g, b, 1.0, th)
        vise.ui.draw_line(cx, cy - sz * 0.28, x2, cy - sz * 0.12, r, g, b, 1.0, th)
        vise.ui.draw_line(x2, cy - sz * 0.12, x2, cy + sz * 0.24, r, g, b, 1.0, th)
        vise.ui.draw_line(x2, cy + sz * 0.24, x2 - sz * 0.16, cy + sz * 0.08, r, g, b, 1.0, th)
        vise.ui.draw_line(x2, cy + sz * 0.24, x2 + sz * 0.16, cy + sz * 0.08, r, g, b, 1.0, th)
    elseif code == 3 and sx ~= 0 then
        -- Keep fork (dim secondary + active branch)
        vise.ui.draw_line(cx, cy + sz * 0.34, cx, cy - sz * 0.05, r, g, b, 1.0, th)
        vise.ui.draw_line(cx, cy - sz * 0.05, cx - sx * sz * 0.24, cy - sz * 0.30, 1.0, 1.0, 1.0, 0.22, th * 0.85)
        vise.ui.draw_line(cx, cy - sz * 0.05, cx + sx * sz * 0.24, cy - sz * 0.30, r, g, b, 1.0, th)
        local tx, ty = cx + sx * sz * 0.24, cy - sz * 0.30
        vise.ui.draw_line(tx, ty, tx - sx * sz * 0.20, ty + sz * 0.04, r, g, b, 1.0, th)
        vise.ui.draw_line(tx, ty, tx - sx * sz * 0.04, ty + sz * 0.20, r, g, b, 1.0, th)
    elseif (code == 2 or code == 4 or code == 5) and sx ~= 0 then
        -- 90 deg or angled turn
        local ang_y = if code == 4 or code == 5 then (cy - sz * 0.24) else (cy - sz * 0.06)
        local tx, ty = cx + sx * sz * 0.30, ang_y
        vise.ui.draw_line(cx, cy + sz * 0.34, cx, cy - sz * 0.06, r, g, b, 1.0, th)
        vise.ui.draw_line(cx, cy - sz * 0.06, tx, ty, r, g, b, 1.0, th)
        if code == 4 or code == 5 then
            vise.ui.draw_line(tx, ty, tx - sx * sz * 0.20, ty + sz * 0.04, r, g, b, 1.0, th)
            vise.ui.draw_line(tx, ty, tx - sx * sz * 0.04, ty + sz * 0.20, r, g, b, 1.0, th)
        else
            vise.ui.draw_line(tx, ty, tx - sx * sz * 0.16, ty - sz * 0.16, r, g, b, 1.0, th)
            vise.ui.draw_line(tx, ty, tx - sx * sz * 0.16, ty + sz * 0.16, r, g, b, 1.0, th)
        end
    else
        -- Straight ahead
        vise.ui.draw_line(cx, cy + sz * 0.34, cx, cy - sz * 0.28, r, g, b, 1.0, th)
        vise.ui.draw_line(cx, cy - sz * 0.28, cx - sz * 0.18, cy - sz * 0.08, r, g, b, 1.0, th)
        vise.ui.draw_line(cx, cy - sz * 0.28, cx + sz * 0.18, cy - sz * 0.08, r, g, b, 1.0, th)
    end
end

local function fmt_alt_m(alt_m: number): string
    local m = math.max(0.0, if B.is_finite(alt_m) then alt_m else 0.0)
    if not ui_use_metric() then
        return string.format("%.0f ft", m * 3.28084)
    end
    return string.format("%.0f m", m)
end

local function fmt_hdg_deg(deg: number): string
    local d = if B.is_finite(deg) then ((deg % 360.0) + 360.0) % 360.0 else 0.0
    local r = math.floor(d + 0.5) % 360
    return string.format("%03d°", r)
end

local function draw_aircraft_box(ox, oy, rw, rh, is_heli: boolean)
    local st: any = B.state
    local alt_m = math.max(0.0, tonumber(st.alt_m) or 0.0)
    local hdg_deg = ((tonumber(st.hdg_deg) or 0.0) % 360.0 + 360.0) % 360.0
    local sid = B.get_ui_status_id()
    local engaged = (B.state.auto == 2)
    local rr, rg, rb = state_rgb(sid)
    local hy = oy + rh * 0.42
    local cx = ox + rw * 0.5

    vise.ui.push_clip_rect(ox, oy, rw, rh)
    -- Sky upper dome & darker ground/radar lower plane (no asphalt, lanes, cars, or peds)
    if is_heli then
        vise.ui.draw_rect(ox, oy, rw, rh, 0.024, 0.044, 0.078, 0.96, 14.0)
        vise.ui.draw_rect(ox, oy, rw, hy - oy, 0.036, 0.068, 0.128, 0.95, 14.0)
    else
        vise.ui.draw_rect(ox, oy, rw, rh, 0.020, 0.036, 0.072, 0.96, 14.0)
        vise.ui.draw_rect(ox, oy, rw, hy - oy, 0.032, 0.062, 0.140, 0.95, 14.0)
    end
    -- Subtle horizon atmosphere glow
    vise.ui.draw_rect(ox, hy - 22.0, rw, 22.0, rr, rg, rb, 0.06, 0.0)
    vise.ui.draw_rect(ox, hy - 8.0, rw, 8.0, rr, rg, rb, 0.12, 0.0)
    vise.ui.draw_line(ox, hy, ox + rw, hy, 0.52, 0.72, 0.96, 0.34, 1.2)

    -- Subtle receding ground grid lines below horizon for speed/depth reference
    for i = -3, 3 do
        if i ~= 0 then
            vise.ui.draw_line(cx + i * 16.0, hy, cx + i * 54.0, oy + rh, 0.40, 0.58, 0.82, 0.08, 1.0)
        end
    end
    for i = 1, 3 do
        local gy = hy + (oy + rh - hy) * (i * i) / 10.5
        vise.ui.draw_line(ox, gy, ox + rw, gy, 0.40, 0.58, 0.82, 0.09, 1.0)
    end

    -- Scrolling compass heading tape near top
    local tape_y = oy + 18.0
    local px_per_deg = rw / 140.0
    local cardinals = { [0] = "N", [45] = "NE", [90] = "E", [135] = "SE", [180] = "S", [225] = "SW", [270] = "W", [315] = "NW" }
    local base_d = math.floor((hdg_deg - 75.0) / 15.0) * 15
    for d = base_d, base_d + 165, 15 do
        local diff = ((d - hdg_deg + 540.0) % 360.0) - 180.0
        if math.abs(diff) <= 68.0 then
            local tx = cx + diff * px_per_deg
            local dn = ((d % 360) + 360) % 360
            local lbl = cardinals[dn]
            local th = if lbl ~= nil then 7.0 elseif (dn % 30) == 0 then 5.0 else 3.0
            local ta = B.clamp(1.0 - math.abs(diff) / 72.0, 0.15, 0.90)
            vise.ui.draw_line(tx, tape_y, tx, tape_y + th, 0.78, 0.86, 0.98, ta * 0.75, if lbl ~= nil then 1.4 else 1.0)
            if lbl ~= nil then
                draw_text_centered(tx, tape_y - 13.0, lbl, 0.80, 0.88, 0.98, ta)
            end
        end
    end
    -- Center lubber marker
    vise.ui.draw_line(cx - 4.0, tape_y + 10.0, cx, tape_y + 4.0, 0.38, 0.65, 0.98, 0.95, 1.5)
    vise.ui.draw_line(cx + 4.0, tape_y + 10.0, cx, tape_y + 4.0, 0.38, 0.65, 0.98, 0.95, 1.5)

    -- Forward flight-path ribbon when engaged
    local acx, acy = cx, oy + rh * 0.68
    if engaged then
        local target_y = if sid == "landing" then (hy + 22.0) else (hy + 4.0)
        vise.ui.draw_line(acx - 22.0, acy + 8.0, cx - 3.0, target_y, rr, rg, rb, 0.20, 6.0)
        vise.ui.draw_line(acx + 22.0, acy + 8.0, cx + 3.0, target_y, rr, rg, rb, 0.20, 6.0)
        vise.ui.draw_line(acx - 16.0, acy + 6.0, cx - 2.0, target_y, rr, rg, rb, 0.78, 1.6)
        vise.ui.draw_line(acx + 16.0, acy + 6.0, cx + 2.0, target_y, rr, rg, rb, 0.78, 1.6)
        vise.ui.draw_line(acx, acy - 16.0, cx, target_y, rr, rg, rb, 0.42, 1.8)
        if sid == "landing" then
            draw_circle_outline(cx, target_y + 4.0, 9.0, 0.13, 0.77, 0.37, 0.78, 1.4, 16)
        end
    end

    -- Soft ground shadow directly below aircraft (fades & shrinks slightly with altitude)
    local alt_k = B.clamp(alt_m / 120.0, 0.0, 1.0)
    local sh_w = 24.0 * (1.0 - alt_k * 0.35)
    local sh_y = acy + 18.0 + alt_k * 10.0
    if sh_y < oy + rh - 24.0 then
        vise.ui.draw_rect(acx - sh_w * 0.5, sh_y, sh_w, 5.0, 0.0, 0.0, 0.0, 0.30 * (1.0 - alt_k * 0.45), 3.0)
    end

    -- Vector aircraft silhouette
    local er, eg, eb = if engaged then 0.38 else 0.58, if engaged then 0.65 else 0.64, if engaged then 0.98 else 0.72
    if sid == "landing" then er, eg, eb = 0.13, 0.77, 0.37 end
    if is_heli then
        -- Helicopter: tail boom, horizontal stabilizer, cabin, skids, animated main rotor disc
        vise.ui.draw_line(acx, acy + 8.0, acx, acy + 26.0, 0.86, 0.90, 0.95, 0.95, 3.0)
        vise.ui.draw_line(acx - 7.0, acy + 23.0, acx + 7.0, acy + 23.0, er, eg, eb, 0.95, 2.0)
        vise.ui.draw_line(acx - 10.0, acy - 7.0, acx - 10.0, acy + 11.0, 0.64, 0.70, 0.78, 0.78, 1.8)
        vise.ui.draw_line(acx + 10.0, acy - 7.0, acx + 10.0, acy + 11.0, 0.64, 0.70, 0.78, 0.78, 1.8)
        vise.ui.draw_rect(acx - 8.5, acy - 12.0, 17.0, 22.0, 0.90, 0.93, 0.97, 0.96, 8.0)
        vise.ui.draw_rect_outline(acx - 8.5, acy - 12.0, 17.0, 22.0, er, eg, eb, 0.95, 8.0, 1.2)
        vise.ui.draw_rect(acx - 5.5, acy - 9.0, 11.0, 8.5, 0.06, 0.10, 0.16, 0.88, 4.0)
        -- Rotor disc + rotating blades
        local ang = (B.get_now_ms() * 0.011) % (math.pi * 2.0)
        local rlen = 25.0
        draw_circle_outline(acx, acy - 1.0, rlen, 0.62, 0.78, 0.98, 0.22, 1.0, 24)
        for k = 0, 1 do
            local a = ang + k * (math.pi * 0.5)
            local bx, by = math.cos(a) * rlen, math.sin(a) * rlen
            vise.ui.draw_line(acx - bx, acy - 1.0 - by, acx + bx, acy - 1.0 + by, 0.94, 0.97, 1.0, 0.62, 1.5)
        end
        draw_circle_filled(acx, acy - 1.0, 2.8, er, eg, eb, 1.0)
    else
        -- Plane: swept main wings, slender fuselage, canopy, tailplane, vertical fin, wingtip nav lights
        local wc_y = acy + 2.0
        -- Swept wing leading/trailing silhouette
        vise.ui.draw_line(acx, wc_y - 7.0, acx - 31.0, wc_y + 9.0, 0.88, 0.92, 0.97, 0.96, 4.2)
        vise.ui.draw_line(acx, wc_y - 7.0, acx + 31.0, wc_y + 9.0, 0.88, 0.92, 0.97, 0.96, 4.2)
        vise.ui.draw_line(acx, wc_y - 1.0, acx - 30.0, wc_y + 9.0, er, eg, eb, 0.75, 1.8)
        vise.ui.draw_line(acx, wc_y - 1.0, acx + 30.0, wc_y + 9.0, er, eg, eb, 0.75, 1.8)
        -- Tailplane
        vise.ui.draw_line(acx, acy + 18.0, acx - 13.0, acy + 24.0, 0.84, 0.88, 0.94, 0.95, 2.8)
        vise.ui.draw_line(acx, acy + 18.0, acx + 13.0, acy + 24.0, 0.84, 0.88, 0.94, 0.95, 2.8)
        -- Fuselage
        vise.ui.draw_rect(acx - 4.5, acy - 20.0, 9.0, 44.0, 0.92, 0.95, 0.98, 0.98, 4.5)
        vise.ui.draw_rect_outline(acx - 4.5, acy - 20.0, 9.0, 44.0, er, eg, eb, 0.95, 4.5, 1.2)
        -- Cockpit glass & dorsal tail stripe
        vise.ui.draw_rect(acx - 2.8, acy - 13.0, 5.6, 8.0, 0.06, 0.10, 0.16, 0.90, 2.5)
        vise.ui.draw_line(acx, acy + 14.0, acx, acy + 23.0, er, eg, eb, 0.95, 1.8)
        -- Wingtip navigation lights (red left / green right)
        draw_circle_filled(acx - 31.0, wc_y + 9.0, 2.0, 0.95, 0.27, 0.27, 0.95)
        draw_circle_filled(acx + 31.0, wc_y + 9.0, 2.0, 0.13, 0.82, 0.42, 0.95)
    end

    -- Corner telemetry pills (ALT bottom-left, HDG bottom-right)
    local alt_txt = "ALT " .. fmt_alt_m(alt_m)
    local aw, ah = ui_measure_text(alt_txt)
    local a_bw = aw + 10.0 * ui_txt_k
    local a_bh = ah + 4.0 * ui_txt_k
    local ay0 = oy + rh - 6.0 * ui_txt_k - a_bh
    vise.ui.draw_rect(ox + 7.0 * ui_txt_k, ay0, a_bw, a_bh, 0.04, 0.06, 0.10, 0.82, 5.0 * ui_txt_k)
    ui_draw_text(ox + 12.0 * ui_txt_k, ay0 + 2.0 * ui_txt_k, alt_txt, 0.82, 0.91, 1.0, 1.0)

    local hdg_txt = "HDG " .. fmt_hdg_deg(hdg_deg)
    local hw_t, hh_t = ui_measure_text(hdg_txt)
    local h_bw = hw_t + 10.0 * ui_txt_k
    local h_bh = hh_t + 4.0 * ui_txt_k
    local hy0 = oy + rh - 6.0 * ui_txt_k - h_bh
    local hx0 = ox + rw - 7.0 * ui_txt_k - h_bw
    vise.ui.draw_rect(hx0, hy0, h_bw, h_bh, 0.04, 0.06, 0.10, 0.82, 5.0 * ui_txt_k)
    ui_draw_text(hx0 + 5.0 * ui_txt_k, hy0 + 2.0 * ui_txt_k, hdg_txt, 0.72, 0.82, 0.96, 1.0)

    vise.ui.pop_clip_rect()
    vise.ui.draw_rect_outline(ox, oy, rw, rh, 1.0, 1.0, 1.0, 0.08, 14.0, 1.0)
end

local function draw_radar_box(ox, oy, rw, rh, dt: number)
    local k = B.state.kind
    if k == 4 or k == 5 then
        draw_aircraft_box(ox, oy, rw, rh, k == 4)
        return
    end
    local is_boat = (B.state.kind == 3)
    local EGO_PROJ_FWD = if is_boat then 24.0 else 7.0
    local PROJ_MAX_FWD = if is_boat then 220.0 else 64.0
    local vis_min_fwd = if is_boat then -25.0 else -4.0
    local vis_max_fwd = if is_boat then 220.0 else 65.0
    local vis_max_lat = if is_boat then 55.0 else 10.5
    local lat_scale = if is_boat then 18.8 else 3.6
    ui_smooth_curve_bins(dt)
    vise.ui.push_clip_rect(ox, oy, rw, rh)
    if is_boat then
        vise.ui.draw_rect(ox, oy, rw, rh, 0.025, 0.055, 0.095, 0.96, 14.0)
    else
        vise.ui.draw_rect(ox, oy, rw, rh, 0.035, 0.043, 0.062, 0.96, 14.0)
    end
    -- Multi-band horizon atmosphere mist (red-tinted on oncoming hazard, teal on water)
    local mr, mg, mb = 0.24, 0.42, 0.88
    if is_boat then mr, mg, mb = 0.14, 0.56, 0.78
    elseif B.get_ui_status_id() == "oncoming" then mr, mg, mb = 0.94, 0.27, 0.27 end
    vise.ui.draw_rect(ox, oy, rw, 16.0, mr, mg, mb, 0.10, 14.0)
    vise.ui.draw_rect(ox, oy + 14.0, rw, 16.0, mr, mg, mb, 0.05, 0.0)
    vise.ui.draw_rect(ox, oy + 28.0, rw, 16.0, mr, mg, mb, 0.015, 0.0)

    local function proj(lat_m: number, fwd_m: number): (number, number, number)
        local t = B.clamp(fwd_m / PROJ_MAX_FWD, -0.06, 1.0)
        local p = if t >= 0.0 then (1.0 - math.pow(1.0 - t, 1.85)) else (t * 1.85)
        local hy = oy + 16.0
        local by = oy + rh - 10.0
        local y = by - p * (by - hy)
        local s = B.clamp(1.0 - p * 0.78, 0.22, 1.08)
        local x = ox + rw * 0.5 + (lat_m / lat_scale) * (rw * 0.17) * s
        return x, y, s
    end

    -- Collect radar cars early so the overtake S-curve can smoothly route around the lead car.
    local ahead_cars = {}
    local rear_cars = {}
    local lead_fwd: number? = nil
    if B.radar_fresh() and B.get_ap_radar() ~= nil and type(B.get_ap_radar().cars) == "table" then
        for _, c in ipairs(B.get_ap_radar().cars) do
            if type(c) == "table" and #c >= 6 then
                local fwd = tonumber(c[1]) or 0
                local lat = tonumber(c[2]) or 0
                if fwd >= vis_min_fwd and fwd <= vis_max_fwd and math.abs(lat) <= vis_max_lat then
                    if fwd > 0.0 then
                        table.insert(ahead_cars, c)
                        if (tonumber(c[5]) or 0) == 1 then lead_fwd = fwd end
                    else
                        table.insert(rear_cars, c)
                    end
                end
            end
        end
        table.sort(ahead_cars, function(a, b) return (tonumber(a[1]) or 0) > (tonumber(b[1]) or 0) end)
        table.sort(rear_cars, function(a, b) return (tonumber(a[1]) or 0) > (tonumber(b[1]) or 0) end)
    end

    local spd_mps = B.get_ui_last_speed_kmh() / 3.6
    if spd_mps > 0.3 then
        ui_scroll = (ui_scroll + spd_mps * dt * 0.85) % 12.0
    end

    -- Read real lane count & ego lateral offset from carriageway center.
    local st_r: any = B.state
    local road_lanes = 2
    local ego_lat_raw = 0.0
    local lat_ok = false
    if (B.get_now_ms() - (tonumber(st_r.roads_at_ms) or -99999.0)) <= 1500.0 then
        local rl_raw = tonumber(st_r.road_lanes) or 2
        road_lanes = if rl_raw <= 1 then 1 elseif rl_raw >= 3 then 3 else 2
        ego_lat_raw = tonumber(st_r.road_ego_lat) or 0.0
        lat_ok = st_r.road_lat_ok == true
    end
    local prev_el = tonumber(st_r.ego_lat_smooth) or 0.0
    local ego_lat_s = if lat_ok then (prev_el + (ego_lat_raw - prev_el) * B.clamp(dt * 6.0, 0.05, 0.4)) else (prev_el * 0.92)
    st_r.ego_lat_smooth = ego_lat_s

    -- Detect real same-direction neighboring lanes from live radar traffic (dir == 1).
    local seen_left_same = false
    local seen_right_same = false
    for _, c in ipairs(ahead_cars) do
        if (tonumber(c[4]) or 0) == 1 then
            local clat = tonumber(c[2]) or 0.0
            if clat >= -5.6 and clat <= -1.9 then seen_left_same = true end
            if clat >= 1.9 and clat <= 5.6 then seen_right_same = true end
        end
    end
    for _, c in ipairs(rear_cars) do
        if (tonumber(c[4]) or 0) == 1 then
            local clat = tonumber(c[2]) or 0.0
            if clat >= -5.6 and clat <= -1.9 then seen_left_same = true end
            if clat >= 1.9 and clat <= 5.6 then seen_right_same = true end
        end
    end
    if seen_left_same then st_r.lane_left_at_ms = B.get_now_ms() end
    if seen_right_same then st_r.lane_right_at_ms = B.get_now_ms() end
    local left_car_mem = (B.get_now_ms() - (tonumber(st_r.lane_left_at_ms) or -99999.0)) < 5000.0
    local right_car_mem = (B.get_now_ms() - (tonumber(st_r.lane_right_at_ms) or -99999.0)) < 5000.0

    -- Never collapse road_lanes below 2 while real same-direction neighbor traffic was seen recently.
    if (left_car_mem or right_car_mem) and road_lanes < 2 then
        road_lanes = 2
    end

    -- Draw the oncoming left lane ONLY when real oncoming traffic is inside the adjacent lane (not across highway medians).
    local close_onc_left = false
    for _, c in ipairs(ahead_cars) do
        if (tonumber(c[4]) or 0) == -1 then
            local clat = tonumber(c[2]) or 0.0
            if clat >= -4.8 and clat <= -1.35 then close_onc_left = true; break end
        end
    end
    if close_onc_left then st_r.close_onc_at_ms = B.get_now_ms() end
    local show_oncoming = close_onc_left or ((B.get_now_ms() - (tonumber(st_r.close_onc_at_ms) or -99999.0)) < 8000.0)

    -- Resolve how many same-direction lanes lie to our LEFT vs RIGHT (ego & blue GPS stay at 0.0).
    local extra = math.max(0, road_lanes - 1)
    local left_same = 0
    local right_same = 0
    if left_car_mem and not right_car_mem then
        left_same = math.max(1, extra)
        right_same = 0
        st_r.last_lane_side = "right"
    elseif right_car_mem and not left_car_mem then
        left_same = 0
        right_same = math.max(1, extra)
        st_r.last_lane_side = "left"
    elseif left_car_mem and right_car_mem then
        left_same = 1
        right_same = math.max(1, extra - 1)
        st_r.last_lane_side = "mid"
    elseif extra == 1 then
        if lat_ok and ego_lat_s > 0.65 then
            left_same, right_same = 1, 0
            st_r.last_lane_side = "right"
        elseif lat_ok and ego_lat_s < -0.65 then
            left_same, right_same = 0, 1
            st_r.last_lane_side = "left"
        elseif st_r.last_lane_side == "right" then
            left_same, right_same = 1, 0
        else
            left_same, right_same = 0, 1
        end
    elseif extra >= 2 then
        if lat_ok and ego_lat_s > 2.0 then
            left_same, right_same = 2, 0
        elseif lat_ok and ego_lat_s < -2.0 then
            left_same, right_same = 0, 2
        else
            left_same, right_same = 1, 1
        end
    end

    -- Find safe arc-length cutoff before a U-turn folds back behind ego or turns past ~98 deg.
    -- Note: in curve_frame_at, nl = df/mag (forward tangent component), nf = -dl/mag.
    local road_max_s = 60.0
    for s_chk = 8.0, 60.0, 2.0 do
        local cf_c, _, _, nl_c = curve_frame_at(s_chk)
        if cf_c < 0.0 or nl_c < -0.15 then
            road_max_s = math.max(8.0, s_chk - 2.0)
            break
        end
    end

    if is_boat then
        -- Open-water wave bands spanning the extended 220 m × ±55 m boat radar box.
        local wave_step = 24.0
        local s_w = -(ui_scroll % wave_step)
        while s_w < 196.0 do
            if s_w >= 0.0 then
                local wx0, wy0, wsc = proj(-vis_max_lat, s_w + EGO_PROJ_FWD)
                local wx1, wy1 = proj(vis_max_lat, s_w + EGO_PROJ_FWD)
                vise.ui.draw_line(wx0, wy0, wx1, wy1, 0.24, 0.62, 0.84, 0.13, 1.0 + 0.5 * wsc)
            end
            s_w += wave_step
        end
    else
    -- Build asphalt strips & lane markings around ego lane (0.0).
    local road_strips = {}
    if show_oncoming then table.insert(road_strips, -(left_same + 1) * 3.6) end
    for i = left_same, 1, -1 do table.insert(road_strips, -i * 3.6) end
    table.insert(road_strips, 0.0)
    for i = 1, right_same do table.insert(road_strips, i * 3.6) end
    for s_m = math.min(56.0, road_max_s - 2.0), 0.0, -4.0 do
        local s_next = math.min(s_m + 4.0, road_max_s)
        local cf0, cl0, nf0, nl0 = curve_frame_at(s_m)
        local cf1, cl1, nf1, nl1 = curve_frame_at(s_next)
        if cf0 >= -1.0 and cf1 >= -1.0 and s_next > s_m + 0.1 then
            local k0 = 1.0 - 0.35 * B.clamp((math.abs(nf0) - 0.55) / 0.45, 0.0, 1.0)
            local k1 = 1.0 - 0.35 * B.clamp((math.abs(nf1) - 0.55) / 0.45, 0.0, 1.0)
            for _, off_l in ipairs(road_strips) do
                local o0, o1 = off_l * k0, off_l * k1
                local x0, y0, sc0 = proj(cl0 + nl0 * o0, cf0 + nf0 * o0 + EGO_PROJ_FWD)
                local x1, y1, sc1 = proj(cl1 + nl1 * o1, cf1 + nf1 * o1 + EGO_PROJ_FWD)
                local sw = math.max(4.0, (3.8 / 3.6) * (rw * 0.17) * ((sc0 + sc1) * 0.5) * 1.18)
                vise.ui.draw_line(x0, y0, x1, y1, 0.09, 0.11, 0.15, 0.44, sw)
            end
        end
    end

    local lane_defs: { { lat: number, kind: string } } = {}
    local yellow_lat = -(left_same * 3.6 + 1.8)
    if show_oncoming then
        table.insert(lane_defs, { lat = yellow_lat - 3.6, kind = "edge" })
        table.insert(lane_defs, { lat = yellow_lat, kind = "amber_dash" })
    else
        table.insert(lane_defs, { lat = yellow_lat, kind = "amber_solid" })
    end
    for i = left_same, 1, -1 do
        table.insert(lane_defs, { lat = -i * 3.6 + 1.8, kind = "dash" })
    end
    for i = 1, right_same do
        table.insert(lane_defs, { lat = i * 3.6 - 1.8, kind = "dash" })
    end
    table.insert(lane_defs, { lat = right_same * 3.6 + 1.8, kind = "edge" })

    for _, ld in ipairs(lane_defs) do
        local lat = ld.lat
        if ld.kind == "edge" or ld.kind == "amber_solid" then
            local cr, cg, cb, ca = 1.0, 1.0, 1.0, 0.26
            if ld.kind == "amber_solid" then cr, cg, cb, ca = 0.96, 0.62, 0.04, 0.55 end
            local px0, py0 = nil, nil
            for s_m = 0.0, road_max_s, 3.0 do
                local cf, cl, nf, nl = curve_frame_at(s_m)
                if cf >= -1.0 then
                    local kl = 1.0 - 0.35 * B.clamp((math.abs(nf) - 0.55) / 0.45, 0.0, 1.0)
                    local x, y, sc = proj(cl + nl * (lat * kl), cf + nf * (lat * kl) + EGO_PROJ_FWD)
                    if px0 ~= nil then
                        vise.ui.draw_line(px0, py0, x, y, cr, cg, cb, ca, 1.0 + 0.7 * sc)
                    end
                    px0, py0 = x, y
                else
                    px0, py0 = nil, nil
                end
            end
        else
            local cr, cg, cb, ca = 1.0, 1.0, 1.0, 0.24
            if ld.kind == "amber_dash" then cr, cg, cb, ca = 0.96, 0.62, 0.04, 0.42 end
            local s_d = -ui_scroll
            while s_d < road_max_s do
                local d0, d1 = math.max(0.0, s_d), math.min(road_max_s, s_d + 5.2)
                if d1 > d0 then
                    local cf0, cl0, nf0, nl0 = curve_frame_at(d0)
                    local cf1, cl1, nf1, nl1 = curve_frame_at(d1)
                    if cf0 >= -1.0 and cf1 >= -1.0 then
                        local k0 = 1.0 - 0.35 * B.clamp((math.abs(nf0) - 0.55) / 0.45, 0.0, 1.0)
                        local k1 = 1.0 - 0.35 * B.clamp((math.abs(nf1) - 0.55) / 0.45, 0.0, 1.0)
                        local x0, y0, sc0 = proj(cl0 + nl0 * (lat * k0), cf0 + nf0 * (lat * k0) + EGO_PROJ_FWD)
                        local x1, y1 = proj(cl1 + nl1 * (lat * k1), cf1 + nf1 * (lat * k1) + EGO_PROJ_FWD)
                        vise.ui.draw_line(x0, y0, x1, y1, cr, cg, cb, ca, 1.0 + 0.6 * sc0)
                    end
                end
                s_d += 12.0
            end
        end
    end

    if B.get_ui_status_id() == "light" and road_max_s >= 13.5 then
        local cf, cl, nf, nl = curve_frame_at(13.5)
        local lx0, ly0 = proj(cl - nl * 1.75, cf - nf * 1.75 + EGO_PROJ_FWD)
        local lx1, ly1 = proj(cl + nl * 1.75, cf + nf * 1.75 + EGO_PROJ_FWD)
        vise.ui.draw_line(lx0, ly0, lx1, ly1, 0.94, 0.27, 0.27, 0.90, 2.8)
    end
    end

    if B.state.auto == 2 then
        -- 1. Main GPS ribbon always stays centered on the real GPS route (only shifts slightly for parking).
        local max_s = math.min(road_max_s, if B.get_ui_status_id() == "light" then 14.5 elseif B.get_ui_status_id() == "parking" then 26.0 else 60.0)
        local rr, rg, rb = state_rgb(B.get_ui_status_id())
        local prev_lx, prev_ly, prev_rx, prev_ry = nil, nil, nil, nil
        for s_m = 0.0, max_s, 2.5 do
            local shift = 0.0
            if B.get_ui_status_id() == "parking" then
                local k = B.clamp((s_m - 4.0) / 18.0, 0.0, 1.0)
                shift = 1.9 * k * k * (3.0 - 2.0 * k)
            end
            local cf, cl, nf, nl
            if is_boat then
                cf, cl, nf, nl = s_m, 0.0, 0.0, 1.0
            else
                cf, cl, nf, nl = curve_frame_at(s_m)
            end
            if cf >= -1.0 then
                local hw = 0.88 * (1.0 - s_m / 120.0)
                local l_off, r_off = shift - hw, shift + hw
                local lx, ly, sc = proj(cl + nl * l_off, cf + nf * l_off + EGO_PROJ_FWD)
                local rx, ry = proj(cl + nl * r_off, cf + nf * r_off + EGO_PROJ_FWD)
                if prev_lx ~= nil then
                    local pmx, pmy = (prev_lx + prev_rx) * 0.5, (prev_ly + prev_ry) * 0.5
                    local mx, my = (lx + rx) * 0.5, (ly + ry) * 0.5
                    local cw_rib = math.max(3.0, math.sqrt((rx - lx) * (rx - lx) + (ry - ly) * (ry - ly)))
                    vise.ui.draw_line(pmx, pmy, mx, my, rr, rg, rb, 0.10, cw_rib * 1.12)
                    vise.ui.draw_line(pmx, pmy, mx, my, rr, rg, rb, 0.22, cw_rib * 0.62)
                    vise.ui.draw_line(pmx, pmy, mx, my, rr, rg, rb, 0.55, math.max(1.2, 2.2 * sc))
                    vise.ui.draw_line(prev_lx, prev_ly, lx, ly, rr, rg, rb, 0.88, math.max(1.0, 1.4 * sc))
                    vise.ui.draw_line(prev_rx, prev_ry, rx, ry, rr, rg, rb, 0.88, math.max(1.0, 1.4 * sc))
                end
                prev_lx, prev_ly, prev_rx, prev_ry = lx, ly, rx, ry
            else
                prev_lx, prev_ly, prev_rx, prev_ry = nil, nil, nil, nil
            end
        end

        -- 2. Clean pulsing amber arrow in front of ego car showing overtake direction.
        if B.get_ui_status_id() == "overtake" then
            local ov_sign = if B.get_ap_overtake_dir() >= 0 then -1.0 else 1.0
            local pulse = 0.72 + 0.28 * math.sin(B.get_now_ms() * 0.008)
            local ax0, ay0, sc0 = proj(ov_sign * 0.15, 2.8 + EGO_PROJ_FWD)
            local ax1, ay1, sc1 = proj(ov_sign * 1.45, 7.6 + EGO_PROJ_FWD)
            -- Soft halo + crisp shaft
            vise.ui.draw_line(ax0, ay0, ax1, ay1, 0.98, 0.72, 0.16, 0.28 * pulse, math.max(5.0, 8.5 * sc0))
            vise.ui.draw_line(ax0, ay0, ax1, ay1, 1.00, 0.80, 0.24, 0.96 * pulse, math.max(2.2, 3.4 * sc0))
            -- Arrowhead chevron aligned with screen-space vector (ax0,ay0) -> (ax1,ay1)
            local vx, vy = ax1 - ax0, ay1 - ay0
            local vlen = math.sqrt(vx * vx + vy * vy)
            if vlen > 2.0 then
                local ux, uy = vx / vlen, vy / vlen
                local px, py = -uy, ux
                local head_len = math.max(7.0, 11.5 * sc1)
                local head_w = math.max(5.0, 8.0 * sc1)
                local wx1, wy1 = ax1 - ux * head_len + px * head_w, ay1 - uy * head_len + py * head_w
                local wx2, wy2 = ax1 - ux * head_len - px * head_w, ay1 - uy * head_len - py * head_w
                vise.ui.draw_line(ax1, ay1, wx1, wy1, 1.00, 0.80, 0.24, 0.96 * pulse, math.max(2.2, 3.2 * sc1))
                vise.ui.draw_line(ax1, ay1, wx2, wy2, 1.00, 0.80, 0.24, 0.96 * pulse, math.max(2.2, 3.2 * sc1))
            end
        end

        if B.get_ui_status_id() == "parking" then
            local cf, cl, nf, nl = curve_frame_at(24.0)
            local px0, py0 = proj(cl + nl * 0.6, cf + nf * 0.6 + EGO_PROJ_FWD)
            local px1, py1 = proj(cl + nl * 3.2, cf + nf * 3.2 + EGO_PROJ_FWD)
            local dx, dy = math.abs(px1 - px0), math.abs(py1 - py0)
            local pxc, pyc = (px0 + px1) * 0.5, (py0 + py1) * 0.5
            local bw, bh = math.max(8.0, dx + 6.0), math.max(8.0, dy + 10.0)
            vise.ui.draw_rect_outline(pxc - bw * 0.5, pyc - bh * 0.5, bw, bh, 0.13, 0.77, 0.37, 0.78, 3.0, 1.4)
        end
    end

    local blink_on = (math.floor(B.get_now_ms() / 240.0) % 2) == 0
    local is_braking = (B.state :: any).ui_braking == true
    local function draw_car(lat_m, proj_fwd, hw_m, br, bg, bb, er, eg, eb, is_ego: boolean, blk: number, oncoming: boolean, is_lead: boolean, hl_m: number?, is_boat: boolean?)
        local wid_m = hw_m * 2.0
        local len_m = (hl_m or 2.4) * 2.0
        local is_moto = (not is_boat) and (wid_m < 1.15)
        local is_truck = (not is_boat) and (not is_moto) and (len_m >= 6.8)
        local is_suv = (not is_boat) and (not is_moto) and (not is_truck) and (len_m >= 5.3 or wid_m >= 2.2)

        local cx, cy, s = proj(lat_m, proj_fwd)
        local cw = if is_moto
            then B.clamp(wid_m * 11.0, 8.0, 12.0) * s
            elseif is_truck
            then B.clamp(hw_m * 12.2, 24.0, 38.0) * s
            elseif is_suv
            then B.clamp(hw_m * 11.8, 21.0, 35.0) * s
            elseif is_boat
            then B.clamp(hw_m * 11.2, 16.0, 30.0) * s
            else B.clamp(hw_m * 11.5, 18.0, 32.0) * s
        local base_h = if is_moto then 12.0 elseif is_truck then 24.0 elseif is_suv then 18.5 elseif is_boat then 20.0 else 15.0
        local ch = (if is_ego then base_h + 1.0 else base_h) * s
        local x0, y0 = cx - cw * 0.5, cy - ch
        local rd = math.max(2.0, (if is_moto then 5.0 elseif is_truck then 3.0 else 4.0) * s)
        local th = math.max(1.5, 2.2 * s)

        if is_boat then
            -- Sleek boat / jet ski silhouette with pointed bow and subtle wake lines
            vise.ui.draw_line(cx - cw * 0.35, cy + 1.5 * s, cx - cw * 0.72, cy + 9.0 * s, 0.38, 0.65, 0.98, 0.40, math.max(1.2, 1.8 * s))
            vise.ui.draw_line(cx + cw * 0.35, cy + 1.5 * s, cx + cw * 0.72, cy + 9.0 * s, 0.38, 0.65, 0.98, 0.40, math.max(1.2, 1.8 * s))
            local stern_y = cy
            local shoulder_y = y0 + ch * 0.42
            local bow_y = y0 - ch * 0.14
            -- Hull shadow
            vise.ui.draw_rect(x0 - cw * 0.06, cy - 2.5 * s, cw * 1.12, math.max(2.5, 4.5 * s), 0.0, 0.0, 0.0, 0.36, rd)
            -- Stern/mid body
            vise.ui.draw_rect(x0, shoulder_y, cw, stern_y - shoulder_y, br, bg, bb, 0.94, math.max(1.5, 2.5 * s))
            -- Tapered bow outline & fill core
            vise.ui.draw_line(x0, shoulder_y, cx, bow_y, er, eg, eb, 1.0, math.max(1.3, 1.8 * s))
            vise.ui.draw_line(x0 + cw, shoulder_y, cx, bow_y, er, eg, eb, 1.0, math.max(1.3, 1.8 * s))
            vise.ui.draw_line(x0, shoulder_y, x0, stern_y, er, eg, eb, 1.0, math.max(1.1, 1.4 * s))
            vise.ui.draw_line(x0 + cw, shoulder_y, x0 + cw, stern_y, er, eg, eb, 1.0, math.max(1.1, 1.4 * s))
            vise.ui.draw_line(x0, stern_y, x0 + cw, stern_y, er, eg, eb, 1.0, math.max(1.1, 1.4 * s))
            vise.ui.draw_line((x0 + cx) * 0.5, (shoulder_y + bow_y) * 0.5, (x0 + cw + cx) * 0.5, (shoulder_y + bow_y) * 0.5, br, bg, bb, 0.94, math.max(2.0, (shoulder_y - bow_y) * 0.45))
            -- Cockpit windshield
            vise.ui.draw_rect(x0 + cw * 0.22, shoulder_y + ch * 0.08, cw * 0.56, ch * 0.24, 0.06, 0.08, 0.12, 0.85, math.max(1.0, 2.0 * s))
            -- Rear stern marker
            vise.ui.draw_rect(cx - cw * 0.16, cy - th - 1.0 * s, cw * 0.32, th, 0.94, 0.27, 0.27, 0.92, 1.0)
            return
        end

        -- Brake-light bloom behind ego
        if is_ego and is_braking then
            vise.ui.draw_rect(x0 - cw * 0.22, cy - 3.0 * s, cw * 1.44, math.max(5.0, 9.0 * s), 0.95, 0.18, 0.18, 0.38, rd + 2.0)
        end
        vise.ui.draw_rect(x0 - cw * 0.08, cy - 3.0 * s, cw * 1.16, math.max(2.5, 5.0 * s), 0.0, 0.0, 0.0, 0.45, rd)
        vise.ui.draw_rect(x0, y0, cw, ch, br, bg, bb, 0.95, rd)
        vise.ui.draw_rect_outline(x0, y0, cw, ch, er, eg, eb, 1.0, rd, math.max(1.0, 1.2 * s))

        if is_moto then
            -- Compact rider helmet dot + single centered light
            draw_circle_filled(cx, y0 + ch * 0.38, math.max(1.8, cw * 0.34), 0.08, 0.10, 0.14, 0.90)
            if oncoming then
                draw_circle_filled(cx, cy - th - 1.0 * s, math.max(1.6, 2.4 * s), 0.98, 0.96, 0.86, 0.98)
            else
                draw_circle_filled(cx, cy - th - 0.8 * s, math.max(1.4, 2.1 * s), 0.94, 0.27, 0.27, 0.96)
            end
        else
            -- Windshield + distinct roof/cargo geometry per class
            if is_truck then
                -- Long flat trailer/box roof highlight
                vise.ui.draw_rect(x0 + cw * 0.10, y0 + ch * 0.08, cw * 0.80, ch * 0.56, 0.10, 0.12, 0.16, 0.42, math.max(1.0, 1.6 * s))
                vise.ui.draw_line(x0 + cw * 0.10, y0 + ch * 0.64, x0 + cw * 0.90, y0 + ch * 0.64, er, eg, eb, 0.38, math.max(0.8, 1.0 * s))
                vise.ui.draw_rect(x0 + cw * 0.14, y0 + ch * 0.68, cw * 0.72, ch * 0.16, 0.06, 0.08, 0.12, 0.78, math.max(1.0, 1.5 * s))
            elseif is_suv then
                -- Taller SUV/pickup flat roof panel + rear glass
                vise.ui.draw_rect(x0 + cw * 0.14, y0 + ch * 0.12, cw * 0.72, ch * 0.26, 0.14, 0.17, 0.22, 0.55, math.max(1.0, 1.8 * s))
                vise.ui.draw_rect(x0 + cw * 0.15, y0 + ch * 0.42, cw * 0.70, ch * 0.30, 0.06, 0.08, 0.12, 0.84, math.max(1.0, 2.0 * s))
            else
                vise.ui.draw_rect(x0 + cw * 0.16, y0 + ch * 0.18, cw * 0.68, ch * 0.40, 0.06, 0.08, 0.12, 0.82, math.max(1.0, 2.0 * s))
            end
            if oncoming then
                -- Warm-white/ice headlights facing ego + subtle glow cone
                vise.ui.draw_rect(x0 + cw * 0.04, cy - 1.0 * s, cw * 0.92, math.max(3.5, 6.0 * s), 0.98, 0.96, 0.86, 0.16, 2.0)
                vise.ui.draw_rect(x0 + cw * 0.10, cy - th - 1.0 * s, cw * 0.22, th, 0.98, 0.96, 0.86, 0.98, 1.0)
                vise.ui.draw_rect(x0 + cw * 0.68, cy - th - 1.0 * s, cw * 0.22, th, 0.98, 0.96, 0.86, 0.98, 1.0)
            elseif is_ego and is_braking then
                -- Full-width bright red Tesla brake lightbar
                vise.ui.draw_rect(x0 + cw * 0.06, cy - th - 1.0 * s, cw * 0.88, th * 1.15, 1.0, 0.16, 0.16, 1.0, 1.0)
            else
                vise.ui.draw_rect(x0 + cw * 0.10, cy - th - 1.0 * s, cw * 0.22, th, 0.94, 0.27, 0.27, 0.95, 1.0)
                vise.ui.draw_rect(x0 + cw * 0.68, cy - th - 1.0 * s, cw * 0.22, th, 0.94, 0.27, 0.27, 0.95, 1.0)
                if is_truck then
                    -- Upper trailer marker lights on trucks/buses
                    vise.ui.draw_rect(x0 + cw * 0.08, y0 + 1.5 * s, cw * 0.12, math.max(1.2, 1.8 * s), 0.96, 0.27, 0.27, 0.88, 1.0)
                    vise.ui.draw_rect(x0 + cw * 0.80, y0 + 1.5 * s, cw * 0.12, math.max(1.2, 1.8 * s), 0.96, 0.27, 0.27, 0.88, 1.0)
                end
            end
        end
        if is_lead then
            local by_top = y0 - 4.5 * s
            vise.ui.draw_line(cx - 5.0 * s, by_top - 2.0 * s, cx, by_top + 1.5 * s, er, eg, eb, 0.92, 1.4)
            vise.ui.draw_line(cx, by_top + 1.5 * s, cx + 5.0 * s, by_top - 2.0 * s, er, eg, eb, 0.92, 1.4)
        end
        if blk ~= 0 and blink_on then
            local bx = if oncoming
                then (if blk > 0 then x0 + cw - 2.0 else x0 + 2.0)
                else (if blk > 0 then x0 + 2.0 else x0 + cw - 2.0)
            draw_circle_filled(bx, y0 + 3.0 * s, math.max(2.0, 2.8 * s), 0.96, 0.62, 0.04, 1.0)
        end
    end

    local function draw_npc_entry(c)
        local fwd, lat, hw = tonumber(c[1]) or 0, tonumber(c[2]) or 0, tonumber(c[3]) or 1.0
        local dir, lead, blk = tonumber(c[4]) or 0, tonumber(c[5]) or 0, tonumber(c[6]) or 0
        local hl = tonumber(c[7]) or 2.4
        local draw_fwd = B.clamp(fwd + EGO_PROJ_FWD, 1.4, if is_boat then 215.0 else 62.0)
        if dir == -1 then
            draw_car(lat, draw_fwd, hw, 0.68, 0.28, 0.28, 0.94, 0.27, 0.27, false, blk, true, false, hl, is_boat)
        elseif lead == 1 then
            if B.get_ui_status_id() == "light" or B.get_ui_status_id() == "overtake" then
                draw_car(lat, draw_fwd, hw, 0.47, 0.53, 0.62, 0.96, 0.62, 0.04, false, blk, false, true, hl, is_boat)
            else
                draw_car(lat, draw_fwd, hw, 0.47, 0.53, 0.62, 0.38, 0.65, 0.98, false, blk, false, true, hl, is_boat)
            end
        else
            draw_car(lat, draw_fwd, hw, 0.39, 0.44, 0.52, 1.0, 1.0, 1.0, false, blk, false, false, hl, is_boat)
        end
    end

    local function draw_ped(lat_m, proj_fwd, in_lane: boolean)
        local cx, cy, s = proj(lat_m, proj_fwd)
        local r_head = math.max(1.4, 2.2 * s)
        local tw = math.max(2.8, 4.8 * s)
        local th = math.max(4.4, 7.6 * s)
        local pr, pg, pb = if in_lane then 0.98 else 0.80, if in_lane then 0.68 else 0.85, if in_lane then 0.16 else 0.92
        -- Soft ground shadow
        vise.ui.draw_rect(cx - tw * 0.72, cy - 1.5 * s, tw * 1.44, math.max(1.8, 3.0 * s), 0.0, 0.0, 0.0, 0.42, 2.0)
        -- Minimalist Tesla FSD pedestrian silhouette (torso capsule + head circle)
        vise.ui.draw_rect(cx - tw * 0.5, cy - th, tw, th, pr, pg, pb, 0.92, math.max(1.2, 2.2 * s))
        draw_circle_filled(cx, cy - th - r_head * 0.95, r_head, pr, pg, pb, 0.96)
        if in_lane then
            draw_circle_outline(cx, cy - th * 0.55, math.max(4.0, 6.2 * s), 0.98, 0.68, 0.16, 0.55, 1.0, 14)
        end
    end

    -- Draw nearby on-foot pedestrians sorted back-to-front behind/around vehicles (skip on water to avoid false fauna/dock hits).
    if not is_boat and B.radar_fresh() and B.get_ap_radar() ~= nil and type(B.get_ap_radar().peds) == "table" then
        local peds = {}
        for _, p in ipairs(B.get_ap_radar().peds) do
            if type(p) == "table" and #p >= 2 then
                local fwd = tonumber(p[1]) or 0.0
                local lat = tonumber(p[2]) or 0.0
                if fwd >= -3.0 and fwd <= 42.0 and math.abs(lat) <= 11.5 then
                    table.insert(peds, { fwd = fwd, lat = lat })
                end
            end
        end
        table.sort(peds, function(a, b) return a.fwd > b.fwd end)
        for _, p in ipairs(peds) do
            local draw_fwd = B.clamp(p.fwd + EGO_PROJ_FWD, 0.9, 52.0)
            local in_lane = p.fwd > 0.0 and p.fwd < 24.0 and math.abs(p.lat) < 2.1
            draw_ped(p.lat, draw_fwd, in_lane)
        end
    end

    for _, c in ipairs(ahead_cars) do draw_npc_entry(c) end

    -- Lead-car following gap bar between ego bumper and lead bumper
    if lead_fwd ~= nil and B.get_ui_last_gap_m() < 900.0 then
        local mid_f = B.clamp(lead_fwd * 0.5 + EGO_PROJ_FWD, EGO_PROJ_FWD + 2.0, 58.0)
        local gr, gg, gb = 0.38, 0.65, 0.98
        if B.get_ui_last_gap_m() < 8.0 then gr, gg, gb = 0.94, 0.27, 0.27
        elseif B.get_ui_last_gap_m() < 18.0 then gr, gg, gb = 0.96, 0.62, 0.04 end
        local gx0, gy0 = proj(-1.1, mid_f)
        local gx1, gy1 = proj(1.1, mid_f)
        vise.ui.draw_line(gx0, gy0, gx1, gy1, gr, gg, gb, 0.72, 2.0)
    end

    -- Blind-spot flank bars beside ego whenever radar is fresh (Standby and engaged)
    if B.radar_fresh() then
        if B.rnum("lsb", 0.0) >= 0.5 then
            local fx0, fy0 = proj(-1.75, 3.5)
            local fx1, fy1 = proj(-1.75, 10.5)
            vise.ui.draw_line(fx0, fy0, fx1, fy1, 0.96, 0.62, 0.04, 0.85, 2.8)
        end
        if B.rnum("rsb", 0.0) >= 0.5 then
            local fx0, fy0 = proj(1.75, 3.5)
            local fx1, fy1 = proj(1.75, 10.5)
            vise.ui.draw_line(fx0, fy0, fx1, fy1, 0.96, 0.62, 0.04, 0.85, 2.8)
        end
    end

    -- Ego vehicle at EGO_PROJ_FWD (uses real radar width/length and boat silhouette when kind == 3)
    local ego_hw = if B.radar_fresh() then math.max(0.42, (B.rnum("mw", 2.1)) * 0.5) else 1.05
    local ego_hl = if B.radar_fresh() then math.max(1.0, (B.rnum("ml", 4.8)) * 0.5) else 2.4
    local ego_is_boat = (B.state.kind == 3)
    if B.state.auto == 2 then
        draw_car(0.0, EGO_PROJ_FWD, ego_hw, 0.90, 0.93, 0.96, 0.38, 0.65, 0.98, true, B.get_ap_blinker(), false, false, ego_hl, ego_is_boat)
    else
        draw_car(0.0, EGO_PROJ_FWD, ego_hw, 0.90, 0.93, 0.96, 0.58, 0.64, 0.72, true, B.get_ap_blinker(), false, false, ego_hl, ego_is_boat)
    end

    -- Rear/blind-spot cars drawn after ego so near-side flanks stay legible
    for _, c in ipairs(rear_cars) do draw_npc_entry(c) end

    -- Corner blinker indicators
    if B.get_ap_blinker() == 1 and blink_on then
        draw_circle_filled(ox + 12, oy + 11, 4.0, 0.96, 0.62, 0.04, 1.0)
    else
        draw_circle_filled(ox + 12, oy + 11, 4.0, 1.0, 1.0, 1.0, 0.14)
    end
    if B.get_ap_blinker() == -1 and blink_on then
        draw_circle_filled(ox + rw - 12, oy + 11, 4.0, 0.96, 0.62, 0.04, 1.0)
    else
        draw_circle_filled(ox + rw - 12, oy + 11, 4.0, 1.0, 1.0, 1.0, 0.14)
    end

    local gtxt = if B.get_ui_last_gap_m() < 900.0
        then (if ui_use_metric() then string.format("%.0f m", B.get_ui_last_gap_m()) else string.format("%.0f ft", B.get_ui_last_gap_m() * 3.28084))
        else "--"
    local gw, gh = ui_measure_text(gtxt)
    local gx1, gy1 = ox + rw - 7.0 * ui_txt_k, oy + rh - 6.0 * ui_txt_k
    local gx0, gy0 = gx1 - gw - 10.0 * ui_txt_k, gy1 - gh - 4.0 * ui_txt_k
    local gbr, gbg, gbb = 0.05, 0.06, 0.08
    local gtr, gtg, gtb = 0.64, 0.68, 0.75
    if B.get_ui_last_gap_m() < 6.0 then
        gbr, gbg, gbb = 0.45, 0.10, 0.10
        gtr, gtg, gtb = 1.0, 0.78, 0.78
    elseif B.get_ui_last_gap_m() < 10.0 then
        gbr, gbg, gbb = 0.42, 0.28, 0.04
        gtr, gtg, gtb = 1.0, 0.88, 0.62
    end
    vise.ui.draw_rect(gx0, gy0, gx1 - gx0, gy1 - gy0, gbr, gbg, gbb, 0.82, 5.0 * ui_txt_k)
    ui_draw_text(gx0 + 5.0 * ui_txt_k, gy0 + 2.0 * ui_txt_k, gtxt, gtr, gtg, gtb, 1.0)

    vise.ui.pop_clip_rect()
    vise.ui.draw_rect_outline(ox, oy, rw, rh, 1.0, 1.0, 1.0, 0.08, 14.0, 1.0)
end

vise.ui.on_hud(function()
    local vw, vh = vise.ui.viewport_size()
    if not B.is_finite(vw) or not B.is_finite(vh) or vw <= 0 or vh <= 0 then
        return
    end
    local dt = if ui_last_hud_ms > 0 then B.clamp((B.get_now_ms() - ui_last_hud_ms) / 1000.0, 0.001, 0.1) else (1.0 / 60.0)
    ui_last_hud_ms = B.get_now_ms()

    local mx, my = ui_mouse_x, ui_mouse_y
    if ui_client_w > 0 and ui_client_h > 0 then
        mx = ui_mouse_x * (vw / ui_client_w)
        my = ui_mouse_y * (vh / ui_client_h)
    end
    local clicked = ui_mouse_click
    ui_mouse_click = false
    local es = B.cfg.language == "es"
    local alpha = B.cfg.glass_alpha
    local k = B.clamp(vh / 1080.0, 0.75, 2.5)
    ui_dpi = k

    -- 1. Draggable Mini-Widget (shown while FSD drives, or while F1 panel is open so it can be positioned)
    if B.cfg.widget_enabled and (B.state.auto == 2 or (B.cfg.widget_always and B.state.car ~= nil) or B.get_ui_panel_open()) then
        local st: any = B.state
        local s = B.cfg.widget_scale * k
        ui_txt_k = s
        local is_boat_hud = (B.state.kind == 3)
        local is_heli_hud = (B.state.kind == 4)
        local is_plane_hud = (B.state.kind == 5)
        local is_air_hud = is_heli_hud or is_plane_hud
        local gps_act = B.gps_event_active()
        local show_nav = (not is_air_hud) and (B.state.auto == 2 or (B.cfg.widget_always and B.state.car ~= nil)) and gps_act
        local nav_h = if show_nav then 34.0 else 0.0
        local w, h = 256.0 * s, (254.0 + nav_h) * s
        local x = if B.cfg.widget_x < 0 then (vw - w - 28.0 * k) else B.cfg.widget_x
        local y = if B.cfg.widget_y < 0 then (vh - h - 28.0 * k) else B.cfg.widget_y
        x = B.clamp(x, 8.0 * k, math.max(8.0 * k, vw - w - 8.0 * k))
        y = B.clamp(y, 8.0 * k, math.max(8.0 * k, vh - h - 8.0 * k))

        if B.get_ui_panel_open() then
            if clicked and ui_hit(mx, my, x, y, w, 52.0 * s) then
                ui_dragging = true
                ui_drag_ox, ui_drag_oy = mx - x, my - y
            end
            if ui_dragging then
                if ui_mouse_down then
                    x = B.clamp(mx - ui_drag_ox, 8.0, math.max(8.0, vw - w - 8.0))
                    y = B.clamp(my - ui_drag_oy, 8.0, math.max(8.0, vh - h - 8.0))
                    B.cfg.widget_x, B.cfg.widget_y = x, y
                else
                    ui_dragging = false
                    B.save_cfg()
                end
            end
        end

        draw_glass(x, y, w, h, 20.0 * s, alpha)
        local engaged = B.state.auto == 2
        local wcx, wcy = x + 28.0 * s, y + 31.0 * s
        local wrad = 17.5 * s
        if engaged then
            draw_circle_filled(wcx, wcy, wrad, 0.24, 0.42, 0.88, 0.22)
            draw_circle_outline(wcx, wcy, wrad, 0.38, 0.65, 0.98, 0.65, 1.1, 24)
            draw_steering_wheel(wcx, wcy, 9.5 * s, 0.38, 0.65, 0.98, 0.96, 0.97, 0.98)
        else
            draw_circle_filled(wcx, wcy, wrad, 1.0, 1.0, 1.0, 0.06)
            draw_circle_outline(wcx, wcy, wrad, 1.0, 1.0, 1.0, 0.14, 1.0, 24)
            draw_steering_wheel(wcx, wcy, 9.5 * s, 0.56, 0.60, 0.66, 0.90, 0.92, 0.95)
        end

        local is_special_hud = is_boat_hud or is_air_hud
        -- Miniature US speed limit sign (hidden on boats/helis/planes; min safe dimensions so 75% scale never clips)
        local lw, lh = math.max(34.0, 36.0 * s), math.max(38.0, 40.0 * s)
        local lx, ly = x + w - lw - 12.0 * s, y + 11.0 * s
        local air_pw = if is_air_hud then math.max(52.0, 56.0 * s) else 0.0
        local hdr_right = if is_air_hud then (x + w - air_pw - 14.0 * s) elseif is_boat_hud then (x + w - 12.0 * s) else lx
        vise.ui.push_clip_rect(x + 50.0 * s, y + 8.0 * s, math.max(10.0, hdr_right - (x + 54.0 * s)), 46.0 * s)
        local is_metric = ui_use_metric()
        local spd_disp = if is_metric then B.get_ui_last_speed_kmh() else (B.get_ui_last_speed_kmh() * 0.621371)
        ui_draw_text(x + 54.0 * s, y + 14.0 * s, string.format(if is_metric then "%.0f km/h" else "%.0f mph", spd_disp), 1.0, 1.0, 1.0, 1.0)
        local mnames = { "Street (100%)", "Cruise (+25%)", "Fast (+55%)", "Race (max)" }
        local mlbl = if is_boat_hud
            then (if engaged then (if es then "Modo barco" else "Boat mode") else (if es then "Barco" else "Boat"))
            elseif is_heli_hud
            then (if engaged then (if es then "Modo heli" else "Heli mode") else "Heli")
            elseif is_plane_hud
            then (if engaged then (if es then "Modo avión" else "Plane mode") else (if es then "Avión" else "Plane"))
            elseif engaged then (mnames[B.clamp(B.get_ap_speed_mode(), 1, 4)] or "Fast")
            else (if es then "En espera" else "Standby")
        ui_draw_text(x + 54.0 * s, y + 32.0 * s, mlbl, if engaged then 0.50 else 0.56, if engaged then 0.69 else 0.60, if engaged then 1.0 else 0.65, 1.0)
        vise.ui.pop_clip_rect()

        if is_air_hud then
            local apx = x + w - air_pw - 12.0 * s
            local alt_val = math.max(0.0, tonumber(st.alt_m) or 0.0)
            vise.ui.draw_rect(apx, ly, air_pw, lh, 0.07, 0.12, 0.22, 0.90, 6.0 * s)
            vise.ui.draw_rect_outline(apx, ly, air_pw, lh, 0.38, 0.65, 0.98, 0.45, 6.0 * s, math.max(1.0, 1.1 * s))
            draw_text_centered(apx + air_pw * 0.5, ly + 3.0 * s, "ALT", 0.60, 0.78, 1.0, 1.0)
            draw_text_centered(apx + air_pw * 0.5, ly + lh * 0.48, fmt_alt_m(alt_val), 0.95, 0.97, 1.0, 1.0)
        elseif not is_special_hud then
            vise.ui.draw_rect(lx, ly, lw, lh, 0.96, 0.96, 0.97, 1.0, 5.0 * s)
            vise.ui.draw_rect_outline(lx, ly, lw, lh, 0.13, 0.15, 0.18, 1.0, 5.0 * s, math.max(1.0, 1.3 * s))
            draw_text_centered(lx + lw * 0.5, ly + 3.0 * s, if is_metric then "LIM" else "MAX", 0.08, 0.09, 0.12, 1.0)
            local ltxt = if B.get_ui_last_limit_kmh() > 1.0
                then (if is_metric then string.format("%.0f", B.get_ui_last_limit_kmh()) else string.format("%.0f", math.floor((B.get_ui_last_limit_kmh() * 0.621371) / 5.0 + 0.5) * 5.0))
                else "--"
            draw_text_centered(lx + lw * 0.5, ly + lh * 0.48, ltxt, 0.06, 0.08, 0.10, 1.0)
        end

        -- Next-turn HUD strip (when fsd:gps active & engaged)
        local rbox_y = y + 58.0 * s
        if show_nav then
            local ny, nh = y + 58.0 * s, 28.0 * s
            local t = st.gps.turn
            local code, side, tdist = 0, 0, tonumber(st.gps.rem_m) or 0.0
            local has_turn = type(t) == "table" and (tonumber(t.code) or 0) > 0
            if has_turn then
                code = math.floor(tonumber(t.code) or 0)
                side = math.floor(tonumber(t.side) or 0)
                tdist = tonumber(t.dist_m) or 0.0
            end
            local near_turn = has_turn and tdist < 80.0
            vise.ui.draw_rect(x + 12.0 * s, ny, w - 24.0 * s, nh, 0.06, 0.08, 0.12, 0.86, 9.0 * s)
            vise.ui.draw_rect_outline(x + 12.0 * s, ny, w - 24.0 * s, nh, if near_turn then 0.38 else 1.0, if near_turn then 0.65 else 1.0, if near_turn then 0.98 else 1.0, if near_turn then 0.32 else 0.08, 9.0 * s, 1.0)
            draw_turn_icon(x + 17.0 * s, ny + 4.0 * s, 20.0 * s, code, side)
            local nav_txt = if es then "Ruta" else "Route"
            if has_turn then
                if code == 7 then nav_txt = if es then "Llegada" else "Arrive"
                elseif code == 6 then nav_txt = if es then "Cambio sentido" else "U-turn"
                elseif code == 3 then nav_txt = if side == 2 then (if es then "Mantén izq." else "Keep left") else (if es then "Mantén der." else "Keep right")
                elseif code == 2 or code == 4 or code == 5 then nav_txt = if side == 2 then (if es then "Gira izq." else "Turn left") else (if es then "Gira der." else "Turn right")
                end
            end
            ui_draw_text(x + 42.0 * s, ny + (nh - 14.0 * s) * 0.5, nav_txt, 0.94, 0.96, 0.99, 1.0)
            local dstr = fmt_dist_m(tdist)
            local dw = ui_measure_text(dstr)
            ui_draw_text(x + w - 18.0 * s - dw, ny + (nh - 14.0 * s) * 0.5, dstr, 0.62, 0.78, 1.0, 1.0)
            rbox_y = y + (58.0 + nav_h) * s
        end

        draw_radar_box(x + 12.0 * s, rbox_y, w - 24.0 * s, 152.0 * s, dt)

        local rr, rg, rb = state_rgb(B.get_ui_status_id())
        local st_txt = if es then "En espera" else "Standby"
        if B.get_ui_status_id() == "cruise" then
            st_txt = if is_boat_hud then (if es then "Navegando al marcador" else "Heading to waypoint")
                elseif is_air_hud then (if es then "Volando al marcador" else "Flying to waypoint")
                else (if es then "Siguiendo GPS" else "Following GPS")
        elseif B.get_ui_status_id() == "air_cruise" then st_txt = if es then "Volando al marcador" else "Flying to waypoint"
        elseif B.get_ui_status_id() == "landing" then st_txt = if es then "Aterrizando" else "Landing"
        elseif B.get_ui_status_id() == "overtake" then st_txt = if es then "Adelantando" else "Overtaking"
        elseif B.get_ui_status_id() == "hold" then st_txt = if es then "Carril libre" else "Holding lane"
        elseif B.get_ui_status_id() == "light" then st_txt = if es then "Detenido" else "Holding at light"
        elseif B.get_ui_status_id() == "oncoming" then st_txt = if es then "Esperando frente" else "Waiting oncoming"
        elseif B.get_ui_status_id() == "parking" then st_txt = if es then "Aparcando" else "Parking"
        end
        draw_circle_filled(x + 19.0 * s, y + h - 18.0 * s, 4.0 * s, rr, rg, rb, 1.0)
        ui_draw_text(x + 29.0 * s, y + h - 26.0 * s, st_txt, 0.90, 0.92, 0.95, 1.0)
        if B.get_ui_panel_open() then
            local dtxt = if es then "Mover" else "Drag"
            local dw = ui_measure_text(dtxt)
            ui_draw_text(x + w - 14.0 * s - dw, y + h - 26.0 * s, dtxt, 0.45, 0.50, 0.58, 1.0)
        elseif B.get_ui_last_dest_left_m() >= 0.0 then
            local rtxt = fmt_dist_m(B.get_ui_last_dest_left_m())
            local rw_t = ui_measure_text(rtxt)
            ui_draw_text(x + w - 16.0 * s - rw_t, y + h - 26.0 * s, rtxt, 0.58, 0.64, 0.72, 1.0)
        end
    end

    -- 2. Optional Coil FSD Pill Toast (top-center; OFF by default; smooth 180 ms fade)
    ui_txt_k = k
    if B.get_ui_toast_title() ~= nil and B.get_now_ms() < B.get_ui_toast_until_ms() then
        local t1 = B.get_ui_toast_title() :: string
        local t2 = B.get_ui_toast_sub()
        local w1 = ui_measure_text(t1)
        local w2 = if #t2 > 0 then ui_measure_text(t2) else 0
        local tw = math.max(w1, w2)
        local pw = tw + 68.0 * k
        local ph = (if #t2 > 0 then 44.0 else 34.0) * k
        local tx, ty = (vw - pw) * 0.5, 34.0 * k
        local ar, ag, ab = 0.24, 0.42, 0.88
        if B.get_ui_toast_color() == "amber" then ar, ag, ab = 0.96, 0.62, 0.04
        elseif B.get_ui_toast_color() == "red" then ar, ag, ab = 0.94, 0.27, 0.27
        elseif B.get_ui_toast_color() == "green" then ar, ag, ab = 0.13, 0.77, 0.37
        end
        local from_ms = tonumber((B.state :: any).ui_toast_from_ms) or B.get_now_ms()
        local fade_k = B.clamp(math.min((B.get_now_ms() - from_ms) / 180.0, (B.get_ui_toast_until_ms() - B.get_now_ms()) / 180.0), 0.0, 1.0)
        local ta = alpha * fade_k
        draw_glass(tx, ty, pw, ph, ph * 0.5, ta)
        vise.ui.draw_rect_outline(tx, ty, pw, ph, ar, ag, ab, 0.45 * fade_k, ph * 0.5, math.max(1.0, 1.1 * k))
        draw_circle_filled(tx + 16.0 * k, ty + ph * 0.5, 4.0 * k, ar, ag, ab, fade_k)
        draw_steering_wheel(tx + 34.0 * k, ty + ph * 0.5, 8.0 * k, ar, ag, ab, 0.92, 0.94, 0.97)
        if #t2 > 0 then
            ui_draw_text(tx + 50.0 * k, ty + 6.0 * k, t1, 1.0, 1.0, 1.0, fade_k)
            ui_draw_text(tx + 50.0 * k, ty + 23.0 * k, t2, 0.62, 0.66, 0.72, fade_k)
        else
            ui_draw_text(tx + 50.0 * k, ty + 9.0 * k, t1, 1.0, 1.0, 1.0, fade_k)
        end
    else
        B.set_ui_toast_title(nil)
    end

    -- 3. Standalone Coil FSD Settings Panel (F1) — resolution-scaled relative to 1080p
    if not B.get_ui_panel_open() then return end
    local pw, ph = 384.0, 674.0
    local pws, phs = pw * k, ph * k
    if ui_panel_x < 0 then
        ui_panel_x = math.max(20.0 * k, vw - pws - 28.0 * k)
    end
    local px = B.clamp(ui_panel_x, 8.0 * k, math.max(8.0 * k, vw - pws - 8.0 * k))
    local py = B.clamp(ui_panel_y, 8.0 * k, math.max(8.0 * k, vh - phs - 8.0 * k))

    -- Drag panel by header
    if clicked and ui_hit(mx, my, px, py, (pw - 60.0) * k, 56.0 * k) then
        ui_panel_drag = true
        ui_pdrag_ox, ui_pdrag_oy = mx - px, my - py
    end
    if ui_panel_drag then
        if ui_mouse_down then
            ui_panel_x = B.clamp(mx - ui_pdrag_ox, 8.0 * k, math.max(8.0 * k, vw - pws - 8.0 * k))
            ui_panel_y = B.clamp(my - ui_pdrag_oy, 8.0 * k, math.max(8.0 * k, vh - phs - 8.0 * k))
            px, py = ui_panel_x, ui_panel_y
        else
            ui_panel_drag = false
        end
    end

    local function pr(dx, dy, dw, dh, r, g, b, a, rad)
        vise.ui.draw_rect(px + dx * k, py + dy * k, dw * k, dh * k, r, g, b, a, (rad or 0.0) * k)
    end
    local function po(dx, dy, dw, dh, r, g, b, a, rad, th)
        vise.ui.draw_rect_outline(px + dx * k, py + dy * k, dw * k, dh * k, r, g, b, a, (rad or 0.0) * k, math.max(1.0, (th or 1.0) * k))
    end
    local function pt(dx, dy, txt, r, g, b, a)
        ui_draw_text(px + dx * k, py + dy * k, txt, r, g, b, a)
    end
    local function ptc(cx_o, dy, txt, r, g, b, a)
        draw_text_centered(px + cx_o * k, py + dy * k, txt, r, g, b, a)
    end
    local function phit(dx, dy, dw, dh): boolean
        return ui_hit(mx, my, px + dx * k, py + dy * k, dw * k, dh * k)
    end

    draw_glass(px, py, pws, phs, 22.0 * k, alpha)

    -- Header: Coil spiral + Coil FSD v2.4.1 + close key chip
    draw_circle_filled(px + 32.0 * k, py + 30.0 * k, 17.0 * k, 0.24, 0.42, 0.88, 0.22)
    draw_circle_outline(px + 32.0 * k, py + 30.0 * k, 17.0 * k, 0.38, 0.65, 0.98, 0.52, math.max(1.0, k), 24)
    draw_coil_spiral(px + 32.0 * k, py + 30.0 * k, 19.0 * k)
    pt(58, 13, "Coil FSD  v2.4.1", 1.0, 1.0, 1.0, 1.0)
    pt(58, 32, "Full Self-Driving · VISE", 0.55, 0.59, 0.65, 1.0)

    local close_txt = vk_label(B.cfg.menu_vk)
    local close_tw = ui_measure_text(close_txt) / k
    local cw, ch = math.max(36.0, close_tw + 16.0), 24.0
    local cx, cy = pw - 16.0 - cw, 18.0
    local close_hov = phit(cx, cy, cw, ch)
    pr(cx, cy, cw, ch, 1.0, 1.0, 1.0, if close_hov then 0.16 else 0.08, 7.0)
    ptc(cx + cw * 0.5, cy + 5, close_txt, 0.85, 0.88, 0.93, 1.0)
    if clicked and close_hov then
        ui_block_until_ms = B.get_now_ms() + 250.0
        ui_set_panel_open(false)
        return
    end

    vise.ui.draw_line(px + 16.0 * k, py + 58.0 * k, px + (pw - 16.0) * k, py + 58.0 * k, 1.0, 1.0, 1.0, 0.08, math.max(1.0, k))

    -- Segmented tabs
    local tx, ty, tw_all = 16, 68, pw - 32
    pr(tx, ty, tw_all, 32, 1.0, 1.0, 1.0, 0.045, 10.0)
    local tlabels = {
        if es then "Conducción" else "Driving",
        if es then "Controles" else "Controls",
        if es then "Pantalla" else "Display",
    }
    local sw = (tw_all - 8) / 3.0
    for i = 1, 3 do
        local bx = tx + 4 + (i - 1) * sw
        local tab_hov = phit(bx, ty + 4, sw, 24)
        if ui_tab == i then
            pr(bx, ty + 4, sw, 24, 1.0, 1.0, 1.0, 0.14, 8.0)
        elseif tab_hov then
            pr(bx, ty + 4, sw, 24, 1.0, 1.0, 1.0, 0.07, 8.0)
        end
        ptc(bx + sw * 0.5, ty + 9, tlabels[i], if ui_tab == i then 1.0 else 0.56, if ui_tab == i then 1.0 else 0.60, if ui_tab == i then 1.0 else 0.66, 1.0)
        if clicked and tab_hov then
            ui_tab = i
            ui_sel = 1
            ui_rebind = nil
        end
    end

    local ry = 114
    local function btn(bx, by, bw, bh, label, active: boolean): boolean
        local hov = phit(bx, by, bw, bh)
        if active then
            pr(bx, by, bw, bh, 0.24, 0.42, 0.88, if hov then 0.92 else 0.36, 9.0)
            po(bx, by, bw, bh, 0.38, 0.65, 0.98, 0.72, 9.0, 1.0)
        else
            pr(bx, by, bw, bh, 1.0, 1.0, 1.0, if hov then 0.12 else 0.055, 9.0)
            po(bx, by, bw, bh, 1.0, 1.0, 1.0, 0.09, 9.0, 1.0)
        end
        ptc(bx + bw * 0.5, by + (bh - 14) * 0.5, label, 0.95, 0.97, 1.0, 1.0)
        return clicked and hov
    end

    local function focus_ring(rx, ryy, rw, rh, rad, focused: boolean)
        if focused then
            po(rx, ryy, rw, rh, 0.38, 0.65, 0.98, 0.92, rad, 1.8)
        end
    end

    local function toggle_row(row_idx: number, title, desc, val: boolean): boolean
        local foc = (ui_sel == row_idx)
        local hov = phit(16, ry, pw - 32, 44)
        pr(16, ry, pw - 32, 44, 1.0, 1.0, 1.0, if foc then 0.09 elseif hov then 0.08 else 0.04, 12.0)
        focus_ring(16, ry, pw - 32, 44, 12.0, foc)
        pt(28, ry + 6, title, 0.95, 0.96, 0.98, 1.0)
        pt(28, ry + 23, desc, 0.55, 0.59, 0.65, 1.0)
        draw_toggle_pill(px + (pw - 66) * k, py + (ry + 11) * k, val)
        local hit = clicked and hov
        ry += 49
        return hit
    end

    if ui_tab == 1 then
        if ui_sel > ui_tab_row_count(1) then ui_sel = ui_tab_row_count(1) end
        if toggle_row(1, if es then "Activar FSD" else "Enable FSD", if es then "GPS, radar, agua y aire" else "GPS, radar, water & air", B.cfg.on) then
            ui_sel = 1; ui_activate_row(1, 1, 0)
        end
        -- Mode pills (row 2; hidden on boats, helicopters, and planes since street limits/lights don't apply)
        local vk = B.state.kind
        if vk == 3 then
            local bmode = B.clamp(B.get_ap_speed_mode(), 1, 3)
            local bpw = (pw - 32 - 8) / 3.0
            local bnames = if es then { "Paseo", "Hurry", "Race" } else { "Cruise", "Hurry", "Race" }
            focus_ring(14, ry - 2, pw - 28, 34, 11.0, ui_sel == 2)
            for bm = 1, 3 do
                if btn(16 + (bm - 1) * (bpw + 4), ry, bpw, 30, bnames[bm], bmode == bm) then
                    ui_sel = 2; B.cfg.default_mode = bm; B.set_ap_speed_mode(bm)
                    if B.state.auto == 2 then B.set_ap_pace_changed(true) end
                    B.save_cfg()
                end
            end
            ry += 35
            local bdescs = if es then {
                if ui_use_metric() then "Paseo: ~54 km/h · atraque suave en los últimos 80 m" else "Paseo: ~34 mph · atraque suave en los últimos 80 m",
                if ui_use_metric() then "Hurry: ~80 km/h · atraque suave en los últimos 80 m" else "Hurry: ~50 mph · atraque suave en los últimos 80 m",
                "Race: velocidad máxima de la IA · atraque suave en los últimos 80 m",
            } else {
                if ui_use_metric() then "Cruise: ~54 km/h · gentle docking within 80 m" else "Cruise: ~34 mph · gentle docking within 80 m",
                if ui_use_metric() then "Hurry: ~80 km/h · gentle docking within 80 m" else "Hurry: ~50 mph · gentle docking within 80 m",
                "Race: AI max speed · gentle docking within 80 m",
            }
            pt(20, ry, bdescs[bmode], 0.56, 0.62, 0.72, 1.0)
            ry += 20
        elseif vk == 4 then
            local hs = ({ 110, 160, 210, 240 })[B.clamp(B.get_ap_speed_mode(), 1, 4)] or 160
            local hs_s = if ui_use_metric() then string.format("%d km/h", hs) else string.format("%.0f mph", hs * 0.621371)
            pr(16, ry, pw - 32, 30, 0.18, 0.34, 0.68, 0.24, 9.0)
            po(16, ry, pw - 32, 30, 0.38, 0.65, 0.98, 0.58, 9.0, 1.0)
            focus_ring(14, ry - 2, pw - 28, 34, 11.0, ui_sel == 2)
            ptc(pw * 0.5, ry + 8, (if es then "Modo heli · Crucero " else "Heli mode · Cruise ") .. hs_s, 0.88, 0.95, 1.0, 1.0)
            if clicked and phit(16, ry, pw - 32, 30) then ui_sel = 2; ui_activate_row(1, 2, 1) end
            ry += 35
            -- Altitude preset pills (40 / 80 / 130 / 200 m; live via LB + D-Pad Up/Down too)
            local alts = { 40, 80, 130, 200 }
            local cur_alt = tonumber(B.cfg.heli_alt) or 80
            local apw = (pw - 32 - 12) / 4.0
            for ai = 1, 4 do
                local av = alts[ai]
                local albl = if ui_use_metric() then string.format("%d m", av) else string.format("%.0f ft", av * 3.28084)
                local active = math.abs(cur_alt - av) < 15
                if btn(16 + (ai - 1) * (apw + 4), ry, apw, 24, albl, active) then
                    B.cfg.heli_alt = av
                    B.save_cfg()
                    B.emit_event("fsd:cmd", { cmd = "set_heli_alt", val = av })
                end
            end
            ry += 28
        elseif vk == 5 then
            local pmode = B.clamp(B.get_ap_speed_mode(), 1, 3)
            local ppw = (pw - 32 - 8) / 3.0
            local pnames = { "Low", "Mid", "High" }
            focus_ring(14, ry - 2, pw - 28, 34, 11.0, ui_sel == 2)
            for pm = 1, 3 do
                if btn(16 + (pm - 1) * (ppw + 4), ry, ppw, 30, pnames[pm], pmode == pm) then
                    ui_sel = 2; B.cfg.default_mode = pm; B.set_ap_speed_mode(pm)
                    if B.state.auto == 2 then B.set_ap_pace_changed(true) end
                    B.save_cfg()
                end
            end
            ry += 35
            local pdescs = if es then {
                if ui_use_metric() then "Low: vuelo tranquilo · descenso suave a 100 m" else "Low: vuelo tranquilo · descenso suave a 330 ft",
                if ui_use_metric() then "Mid: crucero equilibrado · descenso suave a 100 m" else "Mid: crucero equilibrado · descenso suave a 330 ft",
                if ui_use_metric() then "High: velocidad máxima · descenso suave a 100 m" else "High: velocidad máxima · descenso suave a 330 ft",
            } else {
                if ui_use_metric() then "Low: relaxed cruise · smooth descent to 100 m" else "Low: relaxed cruise · smooth descent to 330 ft",
                if ui_use_metric() then "Mid: balanced cruise · smooth descent to 100 m" else "Mid: balanced cruise · smooth descent to 330 ft",
                if ui_use_metric() then "High: top speed · smooth descent to 100 m" else "High: top speed · smooth descent to 330 ft",
            }
            pt(20, ry, pdescs[pmode], 0.56, 0.62, 0.72, 1.0)
            ry += 20
        else
            local mpw = (pw - 32 - 12) / 4.0
            local mnames = { "Street", "Cruise", "Fast", "Race" }
            focus_ring(14, ry - 2, pw - 28, 34, 11.0, ui_sel == 2)
            for m = 1, 4 do
                if btn(16 + (m - 1) * (mpw + 4), ry, mpw, 30, mnames[m], B.get_ap_speed_mode() == m) then
                    ui_sel = 2; B.cfg.default_mode = m; B.set_ap_speed_mode(m)
                    if B.state.auto == 2 then B.set_ap_pace_changed(true) end
                    B.save_cfg()
                end
            end
            ry += 35
            local mdescs = if es then {
                "Street: 100% del límite · respeta semáforos",
                "Cruise: +25% sobre límite · respeta semáforos",
                "Fast: +55% sobre límite · ignora semáforos",
                "Race: sin límite · ignora semáforos",
            } else {
                "Street: 100% road limit · obeys lights",
                "Cruise: +25% over limit · obeys lights",
                "Fast: +55% over limit · ignores red lights",
                "Race: no limit · ignores red lights",
            }
            pt(20, ry, mdescs[B.clamp(B.get_ap_speed_mode(), 1, 4)], 0.56, 0.62, 0.72, 1.0)
            ry += 20
        end
        if toggle_row(3, if es then "Adelantamiento inteligente" else "Smart overtaking", if es then "Fast/Race pasar · Race contrario" else "Fast/Race pass · Race oncoming", B.cfg.overtake) then
            ui_sel = 3; ui_activate_row(1, 3, 0)
        end
        if toggle_row(4, if es then "Anti-derrape en GPS" else "Anti-drift on GPS", if es then "Solo mientras conduce FSD" else "Active only while FSD drives", B.cfg.antidrift) then
            ui_sel = 4; ui_activate_row(1, 4, 0)
        end
        if toggle_row(5, if es then "Intermitentes automáticos" else "Auto turn signals", if es then "Giros y cambios de carril" else "Turns & lane passes", B.cfg.blinkers) then
            ui_sel = 5; ui_activate_row(1, 5, 0)
        end
        if toggle_row(6, if es then "Notificaciones FSD" else "FSD notifications", if es then "Avisos arriba (off por defecto)" else "Top alerts (off by default)", B.cfg.notifications) then
            ui_sel = 6; ui_activate_row(1, 6, 0)
        end
        local cta = if B.state.auto == 2 then (if es then "Detener FSD" else "Disengage FSD") else (if es then "Ir al marcador" else "Drive to waypoint")
        local cta_hov = phit(16, ry + 2, pw - 32, 34)
        pr(16, ry + 2, pw - 32, 34, 0.24, 0.42, 0.88, if cta_hov then 1.0 else 0.88, 11.0)
        focus_ring(14, ry, pw - 28, 38, 12.0, ui_sel == 7)
        ptc(pw * 0.5, ry + 11, cta, 1.0, 1.0, 1.0, 1.0)
        if clicked and cta_hov then
            ui_sel = 7; ui_activate_row(1, 7, 0)
        end
        ry += 42
    elseif ui_tab == 2 then
        local function krow(row_idx: number, label, key, vk)
            local foc = (ui_sel == row_idx)
            local hov = phit(16, ry, pw - 32, 34)
            pr(16, ry, pw - 32, 34, 1.0, 1.0, 1.0, if foc then 0.09 elseif hov then 0.08 else 0.04, 10.0)
            focus_ring(16, ry, pw - 32, 34, 10.0, foc)
            pt(26, ry + 9, label, 0.94, 0.96, 0.98, 1.0)
            local lst = (ui_rebind == key)
            if btn(pw - 134, ry + 4, 108, 26, if lst then (if es then "Pulsa tecla..." else "Press key...") else vk_label(vk), lst) then
                ui_sel = row_idx; ui_rebind = key; ui_prime_rebind()
            end
            ry += 38
        end
        krow(1, if es then "Abrir panel FSD" else "Open FSD panel", "menu_vk", B.cfg.menu_vk)
        krow(2, if es then "Iniciar / rotar" else "Start / cycle (KB)", "kb_start_vk", B.cfg.kb_start_vk)
        krow(3, if es then "Cancelar (gas)" else "Cancel gas (KB)", "kb_cancel_gas_vk", B.cfg.kb_cancel_gas_vk)
        krow(4, if es then "Cancelar (freno)" else "Cancel brake (KB)", "kb_cancel_brake_vk", B.cfg.kb_cancel_brake_vk)
        local function prow(row_idx: number, label, val)
            local foc = (ui_sel == row_idx)
            local hov = phit(16, ry, pw - 32, 34)
            pr(16, ry, pw - 32, 34, 1.0, 1.0, 1.0, if foc then 0.09 elseif hov then 0.08 else 0.04, 10.0)
            focus_ring(16, ry, pw - 32, 34, 10.0, foc)
            pt(26, ry + 9, label, 0.94, 0.96, 0.98, 1.0)
            if btn(pw - 134, ry + 4, 108, 26, val, false) then
                ui_sel = row_idx; ui_activate_row(2, row_idx, 1)
            end
            ry += 38
        end
        prow(5, if es then "Modificador mando" else "Pad modifier", B.cfg.pad_mod)
        prow(6, if es then "Anterior (mando)" else "Pad prev", B.cfg.pad_prev)
        prow(7, if es then "Siguiente (mando)" else "Pad next", B.cfg.pad_next)
        prow(8, if es then "Freno mando" else "Pad brake cancel", B.cfg.pad_cancel_brake)
        prow(9, if es then "Gas mando" else "Pad gas cancel", B.cfg.pad_cancel_gas)
        pt(20, ry + 6, if es then "LB + D-Pad Arriba/Abajo y Numpad 2/- libres" else "LB + D-Pad Up/Down & Numpad 2/- stay free", 0.50, 0.56, 0.65, 1.0)
    else
        -- Row 1: Language
        local h1 = phit(16, ry, pw - 32, 36)
        pr(16, ry, pw - 32, 36, 1.0, 1.0, 1.0, if ui_sel == 1 then 0.09 elseif h1 then 0.08 else 0.04, 10.0)
        focus_ring(16, ry, pw - 32, 36, 10.0, ui_sel == 1)
        pt(28, ry + 10, if es then "Idioma" else "Language", 0.95, 0.96, 0.98, 1.0)
        if btn(pw - 182, ry + 5, 76, 26, "English", not es) then ui_sel = 1; B.cfg.language = "en"; B.save_cfg() end
        if btn(pw - 100, ry + 5, 76, 26, "Español", es) then ui_sel = 1; B.cfg.language = "es"; B.save_cfg() end
        ry += 41
        -- Row 2: Units (Auto / km/h / mph)
        local cur_u = B.cfg.units or "auto"
        local h2 = phit(16, ry, pw - 32, 36)
        pr(16, ry, pw - 32, 36, 1.0, 1.0, 1.0, if ui_sel == 2 then 0.09 elseif h2 then 0.08 else 0.04, 10.0)
        focus_ring(16, ry, pw - 32, 36, 10.0, ui_sel == 2)
        pt(28, ry + 10, if es then "Unidades" else "Units", 0.95, 0.96, 0.98, 1.0)
        if btn(pw - 208, ry + 5, 60, 26, "Auto", cur_u ~= "metric" and cur_u ~= "imperial") then ui_sel = 2; B.cfg.units = "auto"; B.save_cfg() end
        if btn(pw - 144, ry + 5, 60, 26, "km/h", cur_u == "metric") then ui_sel = 2; B.cfg.units = "metric"; B.save_cfg() end
        if btn(pw - 80, ry + 5, 60, 26, "mph", cur_u == "imperial") then ui_sel = 2; B.cfg.units = "imperial"; B.save_cfg() end
        ry += 41
        if toggle_row(3, if es then "Mini-widget en vivo" else "Live mini-widget", if es then "Radar mientras conduce FSD" else "Show radar while FSD drives", B.cfg.widget_enabled) then
            ui_sel = 3; ui_activate_row(3, 3, 0)
        end
        if toggle_row(4, if es then "Mostrar siempre" else "Always show widget", if es then "Ver aunque FSD esté apagado" else "Visible even with no mode active", B.cfg.widget_always) then
            ui_sel = 4; ui_activate_row(3, 4, 0)
        end
        if toggle_row(5, if es then "Curvas GPS reales" else "Real GPS curves", if es then "Dobla carriles y ruta en el widget" else "Bend lanes & path along GPS", B.cfg.gps_curves) then
            ui_sel = 5; ui_activate_row(3, 5, 0)
        end
        if toggle_row(6, if es then "Puntos en minimapa" else "Minimap car dots", if es then "Coches del radar en mapa de GTA" else "Radar dots on native minimap", B.cfg.minimap_dots) then
            ui_sel = 6; ui_activate_row(3, 6, 0)
        end
        local function step_row(row_idx: number, label: string, show_reset: boolean?)
            local foc = (ui_sel == row_idx)
            local hov = phit(16, ry, pw - 32, 32)
            pr(16, ry, pw - 32, 32, 1.0, 1.0, 1.0, if foc then 0.09 elseif hov then 0.08 else 0.04, 10.0)
            focus_ring(16, ry, pw - 32, 32, 10.0, foc)
            pt(28, ry + 8, label, 0.94, 0.96, 0.98, 1.0)
            if show_reset then
                if btn(pw - 152, ry + 3, 50, 26, if es then "Reset" else "Reset", false) then
                    ui_sel = row_idx; B.cfg.widget_x = -1.0; B.cfg.widget_y = -1.0; B.save_cfg()
                end
            end
            if btn(pw - 96, ry + 3, 32, 26, "-", false) then ui_sel = row_idx; ui_activate_row(3, row_idx, -1) end
            if btn(pw - 58, ry + 3, 32, 26, "+", false) then ui_sel = row_idx; ui_activate_row(3, row_idx, 1) end
            ry += 35
        end
        step_row(7, string.format(if es then "Escala: %.0f%%" else "Scale: %.0f%%", B.cfg.widget_scale * 100), false)
        step_row(8, string.format(if es then "Opacidad: %.0f%%" else "Opacity: %.0f%%", B.cfg.glass_alpha * 100), false)
        step_row(9, if B.cfg.widget_x < 0 then (if es then "Posición X: Auto" else "Widget X: Auto") else string.format(if es then "Posición X: %.0f" else "Widget X: %.0f", B.cfg.widget_x), false)
        step_row(10, if B.cfg.widget_y < 0 then (if es then "Posición Y: Auto" else "Widget Y: Auto") else string.format(if es then "Posición Y: %.0f" else "Widget Y: %.0f", B.cfg.widget_y), true)
        -- Row 11: Test toast
        local f11 = (ui_sel == 11)
        local h11 = phit(16, ry, pw - 32, 28)
        pr(16, ry, pw - 32, 28, 0.24, 0.42, 0.88, if f11 then 0.45 elseif h11 then 0.34 else 0.22, 9.0)
        focus_ring(16, ry, pw - 32, 28, 9.0, f11)
        ptc(pw * 0.5, ry + 6, if es then "Probar aviso" else "Test toast", 0.96, 0.98, 1.0, 1.0)
        if clicked and h11 then ui_sel = 11; ui_activate_row(3, 11, 0) end
        ry += 33
        -- Row 12: Debug log
        if toggle_row(12, if es then "Log de depuración" else "Debug log", if es then "Detalles extra en vise.log" else "Extra events in vise.log", B.cfg.debug_log) then
            ui_sel = 12; ui_activate_row(3, 12, 0)
        end
    end

    -- Footer: live radar/GPS telemetry + compact navigation hint
    vise.ui.draw_line(px + 16.0 * k, py + (ph - 36.0) * k, px + (pw - 16.0) * k, py + (ph - 36.0) * k, 1.0, 1.0, 1.0, 0.08, math.max(1.0, k))
    local r_ok = B.radar_fresh()
    local g_ok = B.gps_event_active()
    draw_circle_filled(px + 22.0 * k, py + (ph - 19.0) * k, 3.5 * k, if r_ok then 0.13 else 0.45, if r_ok then 0.77 else 0.49, if r_ok then 0.37 else 0.56, 1.0)
    local tel_txt = (if r_ok then "Radar 10 Hz" else (if es then "Radar off" else "Radar offline")) .. (if g_ok then " · GPS" else "")
    pt(30, ph - 26, tel_txt, if r_ok then 0.76 else 0.50, if r_ok then 0.84 else 0.55, if r_ok then 0.92 else 0.62, 1.0)
    local nav_hint = "LB/RB · D-Pad · A · B"
    local nhw = ui_measure_text(nav_hint) / k
    pt(pw - 16 - nhw, ph - 26, nav_hint, 0.50, 0.56, 0.65, 1.0)
end)

    return {
        poll_panel_keys = ui_poll_panel_keys,
        update_visuals = ui_update_visuals,
        clear_blips = ui_clear_blips,
        release_controls = ui_release_game_controls,
    }
end

return M
