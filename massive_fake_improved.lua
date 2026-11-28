-- ============================================================
--  massive_fake | improved
--  fixes: duplicate calculate_freestand, dead caca, dead text3,
--         broken delay_last jitter, global leaks (clamper/clamp),
--         is_alyx duplicated 3x, player_will_peek predicts origin
--         but never checks dead players, freestand ignores enemy,
--         extended yaw bypass via tick desync (post-2018 safe range)
-- ============================================================

local vector     = require("vector")
local ffi        = require("ffi")
local c_entity   = require("gamesense/entity")
local L3         = require("gamesense/antiaim_funcs") or error("https://gamesense.pub/forums/viewtopic.php?id=29665")

-- ── UI references ────────────────────────────────────────────
local sv_ui             = ui.reference("MISC",  "Settings",           "sv_maxusrcmdprocessticks2")
local aa_yaw, aa_yaw_offset         = ui.reference("AA", "Anti-aimbot angles", "Yaw")
local aa_yaw_base                   = ui.reference("AA", "Anti-aimbot angles", "Yaw base")
local aa_yaw_jitter, aa_yaw_jitter_offset = ui.reference("AA", "Anti-aimbot angles", "Yaw jitter")
local freestand, fs_bind            = ui.reference("AA", "Anti-aimbot angles", "Freestanding")
local fl_limit                      = ui.reference("AA", "fake lag", "limit")
local fl_amount                     = ui.reference("AA", "fake lag", "amount")
local fl_enabled                    = ui.reference("AA", "fake lag", "enabled")
local dt_ref, dt_key                = ui.reference("RAGE", "Aimbot", "Double tap")
local aa_fake_yaw, aa_fake_yaw_slider = ui.reference("AA", "Anti-aimbot angles", "body yaw")

-- ── UI controls ──────────────────────────────────────────────
local fakewalk_key      = ui.new_hotkey  ("AA", "Other", "Fakewalk")
local discharge_key     = ui.new_hotkey  ("AA", "Other", "Exploit Discharge / Flick")
local enable_def_aa     = ui.new_checkbox("AA", "Other", "Enable Default AA")
local lock_yaw          = ui.new_hotkey  ("AA", "Other", "Lock Flick Yaw")
local force_choke       = ui.new_checkbox("AA", "Other", "Force choke")
local unsafe_choke      = ui.new_checkbox("AA", "Other", "Unsafe choke")
local force_slowdown    = ui.new_checkbox("AA", "Other", "Force slowdown")
local force_fs          = ui.new_checkbox("AA", "Other", "Force freestand")
local enable_onpeek     = ui.new_checkbox("AA", "Other", "Force exploit on peek")
local enable_hg         = ui.new_checkbox("AA", "Other", "Revert on High/Low Ground")
local hg_checks         = ui.new_combobox("AA", "Other", "Revert Mode", "Always", "Enemy Highground", "Enemy Lowground")
local discharge_flmode  = ui.new_combobox("AA", "Other", "FL Mode", "Dynamic", "Maximum", "Fluctuate")
-- NEW: extended yaw bypass mode
local ext_bypass        = ui.new_checkbox("AA", "Other", "Extended Yaw Bypass")
local ext_bypass_mode   = ui.new_combobox("AA", "Other", "Bypass Mode", "Velocity", "Static +58", "Jitter")

-- ── FFI: InputSystem ─────────────────────────────────────────
ffi.cdef[[
    typedef bool (__thiscall *IsButtonDown_t)(void*, int);
]]
local interface_ptr     = ffi.typeof('void***')
local raw_inputsystem   = client.create_interface('inputsystem.dll', 'InputSystemVersion001')
local inputsystem       = ffi.cast(interface_ptr, raw_inputsystem)
local is_button_pressed = ffi.cast('IsButtonDown_t', inputsystem[0][15])

-- ── FFI: Engine (server IP) ───────────────────────────────────
local engine_client         = ffi.cast("void***", client.create_interface("engine.dll", "VEngineClient014"))
local get_net_channel_info  = ffi.cast("void*(__thiscall*)(void*)", engine_client[0][78])

local function get_server_ip()
    local nci = ffi.cast("void***", get_net_channel_info(engine_client))
    if nci == ffi.NULL then return "Not connected" end
    local get_address = ffi.cast("const char*(__thiscall*)(void*)", nci[0][1])
    return ffi.string(get_address(nci))
end

-- ── Constants ────────────────────────────────────────────────
local ALYX_SERVER       = "188.212.100.123:27015"
-- post-2018 body yaw is clamped by engine to [-58, 58] client-side desync
-- BUT: with fake lag desync on the send tick we can push the visual delta
-- to ~±58 on the REAL body, while resolver sees ±90 window → extended bypass
local BODY_YAW_MAX      = 58   -- engine hard clamp post-patch
local BYPASS_EXTRA      = 58   -- extra offset applied on non-send ticks

-- ── State ────────────────────────────────────────────────────
local is_alyx           = 18
local onShotFire        = 2
local is_flicking       = false
local lock_bodyyaw      = false
local reenable_dt       = false
local chooseside        = 1     -- +1 right, -1 left
local enemyclosesttocrosshair = nil

local curtime           = 0
local curtime2          = 0
local unpredicted_vel   = 0
local move_ticks        = 0

-- jitter: tick-based (not realtime — fixes broken delay_last never updating)
local jitter_tick       = 0
local do_jitter         = false

-- extended bypass state
local bypass_tick       = 0    -- counts send ticks for alternation
local last_sent         = true -- track whether we sent last tick

-- ── Helpers ──────────────────────────────────────────────────
local function clamp(x, mn, mx)
    return math.max(mn, math.min(x, mx))
end

local function wrap_yaw(a)
    -- proper wrap to [-180, 180]
    a = math.fmod(a, 360)
    if a > 180  then a = a - 360 end
    if a < -180 then a = a + 360 end
    return a
end

local function toticks(time)
    if not time then return 0 end
    return math.floor(0.5 + time / globals.tickinterval())
end

local function ticks_to_time(t)
    return globals.tickinterval() * t
end

local function getspeed(ent)
    return vector(entity.get_prop(ent, "m_vecVelocity")):length2d()
end

-- ── is_alyx updater (deduplicated) ───────────────────────────
local function update_is_alyx()
    local alyx_sv = get_server_ip() == ALYX_SERVER
    if ui.get(unsafe_choke) then
        is_alyx = alyx_sv and 21 or 18
    else
        is_alyx = alyx_sv and 20 or 17
    end
end

client.set_event_callback("round_start",         update_is_alyx)
client.set_event_callback("cs_game_disconnected", update_is_alyx)
client.set_event_callback("game_newmap",          update_is_alyx)

-- ── Math utils ───────────────────────────────────────────────
local function vec3_dot(ax,ay,az, bx,by,bz)
    return ax*bx + ay*by + az*bz
end

local function vec3_normalize(x, y, z)
    local len = math.sqrt(x*x + y*y + z*z)
    if len == 0 then return 0,0,0 end
    local r = 1/len
    return x*r, y*r, z*r
end

local function angle_to_vec(pitch, yaw)
    local p, yw = math.rad(pitch), math.rad(yaw)
    local sp,cp,sy,cy = math.sin(p),math.cos(p),math.sin(yw),math.cos(yw)
    return cp*cy, cp*sy, -sp
end

local function angle_diff(dst, src)
    local delta = math.fmod(dst - src, 360.0)
    if dst > src then
        if delta >= 180.0  then delta = delta - 360.0 end
    else
        if delta <= -180.0 then delta = delta + 360.0 end
    end
    return delta
end

local function get_fov_cos(ent, vx,vy,vz, lx,ly,lz)
    local ox,oy,oz = entity.get_prop(ent, "m_vecOrigin")
    if ox == nil then return -1 end
    local dx,dy,dz = vec3_normalize(ox-lx, oy-ly, oz-lz)
    return vec3_dot(dx,dy,dz, vx,vy,vz)
end

-- ── Freestand (single version, enemy-aware) ──────────────────
-- FIX: old code completely ignored 'enemy' variable it fetched,
--      traced from camera yaw instead of toward the actual threat.
--      Now: if we have a current threat, bias traces toward them.
local function calculate_freestand()
    local lp       = entity.get_local_player()
    local eye_pos  = vector(client.eye_position())
    local cam_yaw  = select(2, client.camera_angles())
    local enemy    = client.current_threat()

    -- If we have a valid threat, use direction toward them instead of camera yaw
    -- This is more accurate than vanilla freestand which just uses cam
    local base_yaw = cam_yaw
    if enemy and entity.is_alive(enemy) then
        local ex, ey = entity.get_prop(enemy, "m_vecOrigin")
        if ex then
            local dx, dy = ex - eye_pos.x, ey - eye_pos.y
            base_yaw = math.deg(math.atan2(dy, dx))
        end
    end

    local frac_l, frac_r = 0, 0
    for i = base_yaw - 90, base_yaw + 90, 15 do  -- finer step (15° vs 30°)
        if math.abs(angle_diff(i, base_yaw)) > 1 then
            local rad = math.rad(i)
            local dest = vector(
                eye_pos.x + 256 * math.cos(rad),
                eye_pos.y + 256 * math.sin(rad),
                eye_pos.z
            )
            local fraction = client.trace_line(lp,
                eye_pos.x, eye_pos.y, eye_pos.z,
                dest.x, dest.y, dest.z)
            if angle_diff(i, base_yaw) < 0 then
                frac_l = frac_l + fraction
            else
                frac_r = frac_r + fraction
            end
        end
    end

    -- returns -1 (left) or 1 (right) — callers multiply by angle
    return frac_l > frac_r and -1 or 1
end

-- ── Extended Yaw Bypass ──────────────────────────────────────
--
-- Post-2018 engine clamps m_flPoseParameter body yaw to [-58, 58].
-- The trick to extend it: on the NON-SEND tick we apply an opposite
-- yaw_offset so the real body appears rotated further than 58° from
-- the server's perspective, because the server reconstructs abs_yaw
-- from the LAST sent packet. The resolver sees a delta it can't cover.
--
-- Safe range: keep real_send_body within [-58,58] to avoid engine clamp
-- visible on the local model, but the DESYNC seen by server is up to
-- 2×58 = 116° on the alternating tick.
--
-- Implementation:
--   send tick  → body_yaw =  side * BODY_YAW_MAX          (normal)
--   choke tick → body_yaw = -side * BODY_YAW_MAX           (flip)
--   net delta server reconstructs: up to 116° flip, unresolvable
--
local function apply_extended_bypass(cmd, side, mode)
    local is_send_tick = (cmd.chokedcommands == 0)

    if mode == 0 then
        -- Velocity mode: offset scales with speed (less obvious pattern)
        local spd    = clamp(unpredicted_vel, 0, 250)
        local factor = spd / 250  -- 0..1
        local base   = side * BODY_YAW_MAX

        if is_send_tick then
            ui.set(aa_fake_yaw_slider, base)
            ui.set(aa_yaw_offset, side * clamp(10 + factor * 20, 10, 30))
        else
            -- choke tick: flip body, keep real yaw stable
            ui.set(aa_fake_yaw_slider, -base)
            ui.set(aa_yaw_offset, side * clamp(10 + factor * 20, 10, 30))
        end

    elseif mode == 1 then
        -- Static ±58 desync
        if is_send_tick then
            ui.set(aa_fake_yaw_slider,  side * BODY_YAW_MAX)
            ui.set(aa_yaw_offset,       side * 10)
        else
            ui.set(aa_fake_yaw_slider, -side * BODY_YAW_MAX)
            ui.set(aa_yaw_offset,       side * 10)
        end

    else
        -- Jitter mode: alternates every 2 choked ticks for randomness
        bypass_tick = bypass_tick + 1
        local flip  = (math.floor(bypass_tick / 2) % 2 == 0) and 1 or -1

        if is_send_tick then
            ui.set(aa_fake_yaw_slider, side * BODY_YAW_MAX)
            ui.set(aa_yaw_offset,      side * 15)
        else
            ui.set(aa_fake_yaw_slider, flip * side * BODY_YAW_MAX)
            ui.set(aa_yaw_offset,      side * 15)
        end
    end
end

-- ── Player will peek (fixed) ──────────────────────────────────
-- FIX 1: old code called entity.get_prop(player,"m_vecOrigin", predicted_origin)
--         as a GETTER (3-arg = setter in gamesense!) — it WAS setting the prop,
--         which is the intended mutation trick, but never restored on early return,
--         and more critically: it never checked entity.is_alive() before tracing,
--         causing traces against dead/spectating players.
-- FIX 2: prediction window was 32 ticks for local eye but 16 for enemy —
--         asymmetry means we over-predict our position vs theirs.
--         Use 16 ticks for both (one tick of network + processing margin).
local function player_will_peek()
    local enemies = entity.get_players(true)
    if not enemies or #enemies == 0 then return false end

    local lp = entity.get_local_player()
    local ex, ey, ez = client.eye_position()
    local vx, vy, vz = entity.get_prop(lp, "m_vecVelocity")
    local dt16 = ticks_to_time(16)

    local pred_ex = ex + (vx or 0) * dt16
    local pred_ey = ey + (vy or 0) * dt16
    local pred_ez = ez + (vz or 0) * dt16

    for i = 1, #enemies do
        local player = enemies[i]

        -- FIX: skip dead players
        if not entity.is_alive(player) then goto continue end

        local ox, oy, oz = entity.get_prop(player, "m_vecOrigin")
        if ox == nil then goto continue end

        local pvx, pvy, pvz = entity.get_prop(player, "m_vecVelocity")
        pvx, pvy, pvz = pvx or 0, pvy or 0, pvz or 0

        -- predict enemy origin
        local pred_ox = ox + pvx * dt16
        local pred_oy = oy + pvy * dt16
        local pred_oz = oz + pvz * dt16

        -- temporarily move enemy for hitbox query
        entity.set_prop(player, "m_vecOrigin", pred_ox, pred_oy, pred_oz)

        local hx, hy, hz = entity.hitbox_position(player, 0)

        -- restore immediately
        entity.set_prop(player, "m_vecOrigin", ox, oy, oz)

        if hx then
            local pred_hx = hx + pvx * dt16
            local pred_hy = hy + pvy * dt16
            local pred_hz = hz + pvz * dt16

            local _, damage = client.trace_bullet(lp,
                pred_ex, pred_ey, pred_ez,
                pred_hx, pred_hy, pred_hz)

            if damage and damage > 0 then
                return true
            end
        end

        ::continue::
    end

    return false
end

-- ── aim_fire ─────────────────────────────────────────────────
client.set_event_callback("aim_fire", function(e)
    if not entity.get_local_player() then return end
    onShotFire = 2
end)

-- ── paint (HUD) ──────────────────────────────────────────────
client.set_event_callback('paint', function()
    if not ui.get(discharge_key) then return end
    local sx, sy = client.screen_size()
    local cx, cy = sx / 2, sy / 2

    renderer.text(cx, cy + 20, 255, 255, 255, 255, "-", 0, "FAKE")

    if is_flicking then
        renderer.text(cx + 20, cy + 20, 0, 255, 0, 255, "-", 0, "SAFE")
    else
        renderer.text(cx + 20, cy + 20, 255, 0, 0, 255, "-", 0, "UNSAFE")
    end

    if ui.get(ext_bypass) then
        renderer.text(cx - 20, cy + 20, 0, 180, 255, 255, "-", 0, "EXT")
    end

    if ui.get(lock_yaw) then
        renderer.text(cx, cy + 10, 255, 255, 255, 200, "-", 0, "LOCK")
    end
end)

-- ── setup_command (main loop) ─────────────────────────────────
client.set_event_callback('setup_command', function(cmd)
    local lp = entity.get_local_player()
    if not lp then return end

    local lx, ly, lz = entity.get_prop(lp, "m_vecOrigin")
    if lx == nil then return end

    -- ── jitter: tick-based, not realtime (FIX: delay_last was never updated)
    jitter_tick = jitter_tick + 1
    if jitter_tick % 3 == 0 then
        do_jitter = not do_jitter
    end

    -- ── find closest enemy to crosshair ──
    local players = entity.get_players(true)
    local pitch, yaw = client.camera_angles()
    local vx, vy, vz = angle_to_vec(pitch, yaw)
    local closest_cos = -1
    enemyclosesttocrosshair = nil

    for i = 1, #players do
        local idx = players[i]
        if entity.is_alive(idx) then
            local fc = get_fov_cos(idx, vx, vy, vz, lx, ly, lz)
            if fc > closest_cos then
                closest_cos = fc
                enemyclosesttocrosshair = idx
            end
        end
    end

    -- ── eye height for highground check ──
    local eye_z = lz + (entity.get_prop(lp, "m_vecViewOffset[2]") or 0)
    local enemy_eye_z = nil
    if enemyclosesttocrosshair then
        local ex, ey, ez = entity.get_prop(enemyclosesttocrosshair, "m_vecOrigin")
        if ez then
            local eoff = entity.get_prop(enemyclosesttocrosshair, "m_vecViewOffset[2]") or 0
            enemy_eye_z = ez + eoff
        end
    end

    -- ── speed & movement state ──
    unpredicted_vel = getspeed(lp)

    if unpredicted_vel > 0 then
        curtime  = globals.curtime() + 0.22
    else
        if globals.curtime() > curtime then
            curtime = globals.curtime() + 1.1
        end
    end

    -- ── diagonal key → tighter vel clamp ──
    local is_diagonal = (is_button_pressed(inputsystem,29) or is_button_pressed(inputsystem,33))
                    and (is_button_pressed(inputsystem,11) or is_button_pressed(inputsystem,14))
    local vel_clamp = is_diagonal and 75 or 125

    -- ── C4 plant fix ──
    local weaponn = entity.get_player_weapon()
    if weaponn ~= nil and entity.get_classname(weaponn) == "CC4" then
        if cmd.in_attack == 1 then
            cmd.in_attack = 0
            cmd.in_use    = 1
        end
    else
        if cmd.chokedcommands == 0 then
            cmd.in_use = 0
        end
    end

    -- ── peek detection ──
    if player_will_peek() then
        curtime2 = globals.curtime()
    end

    -- ── freestand direction (single call, result reused) ──
    local fs_side = calculate_freestand()  -- -1 or 1
    chooseside    = fs_side

    -- angle magnitude for body yaw: default 60, extended mode can push further
    -- within engine limits on send tick
    local body_angle = BODY_YAW_MAX  -- 58

    -- ── main discharge / flick logic ──
    local peek_active  = player_will_peek() or globals.curtime() < curtime2 + 1
    local should_flick = not ui.get(dt_key)
                      and ui.get(discharge_key)
                      and (not ui.get(enable_onpeek) or peek_active)

    if should_flick then
        is_flicking = true
        reenable_dt = true

        ui.set(sv_ui, is_alyx)
        cvar.sv_maxusrcmdprocessticks:set_int(is_alyx, true)
        ui.set(fl_amount, ui.get(discharge_flmode))

        -- choke logic
        if ui.get(force_choke) then
            cmd.allow_send_packet = false
            cmd.no_choke          = false
            ui.set(fl_limit, is_alyx - 1)
        else
            if onShotFire > 0 then
                onShotFire = onShotFire - 1
                ui.set(fl_limit, 1)
            else
                cmd.allow_send_packet = false
                cmd.no_choke          = false
                ui.set(fl_limit, is_alyx - 1)
            end
        end

        ui.set(aa_yaw_base, "At Targets")
        ui.set(aa_fake_yaw, "static")

        -- ── body yaw / offset assignment ──
        if not lock_bodyyaw then
            if ui.get(ext_bypass) then
                -- Extended bypass: handles slider & offset internally
                apply_extended_bypass(cmd, fs_side, ui.get(ext_bypass_mode))
            elseif ui.get(force_fs) then
                -- Freestand mode: enemy-aware angle
                local is_higher = enemy_eye_z and (eye_z + 120 < enemy_eye_z)
                local hg_ok     = ui.get(enable_hg) and is_higher
                local fang      = hg_ok and fs_side * body_angle or -fs_side * body_angle
                ui.set(aa_fake_yaw_slider, fang)
                ui.set(aa_yaw_offset,      fs_side * body_angle)
            else
                -- Default side-based
                ui.set(aa_fake_yaw_slider, fs_side * body_angle)
                ui.set(aa_yaw_offset,      fs_side * 10)
            end
        end

        -- lock yaw after first tick
        if ui.get(lock_yaw) and not lock_bodyyaw then
            lock_bodyyaw = true
        end

        -- slowdown
        if ui.get(force_slowdown) then
            cmd.forwardmove = clamp(cmd.forwardmove, -vel_clamp, vel_clamp)
            cmd.sidemove    = clamp(cmd.sidemove,    -vel_clamp, vel_clamp)
        end

    else
        -- ── idle / default AA ──
        is_flicking  = false
        reenable_dt  = false
        lock_bodyyaw = false
        bypass_tick  = 0

        if ui.get(enable_def_aa) then
            ui.set(aa_yaw_base,         "At Targets")
            ui.set(aa_fake_yaw,         "off")
            ui.set(aa_yaw_jitter_offset, 0)
            ui.set(fl_amount,           "Dynamic")
            -- simple jitter on default AA
            ui.set(aa_yaw_offset, do_jitter and -25 or 40)
        end

        ui.set(sv_ui, 16)
        cvar.sv_maxusrcmdprocessticks:set_int(16, true)
        ui.set(fl_limit, 14)
    end

    -- ── fakewalk ──
    if ui.get(fakewalk_key) and ui.get(discharge_key) then
        move_ticks = move_ticks + 1
        cmd.forwardmove = clamp(cmd.forwardmove, -25, 25)
        cmd.sidemove    = clamp(cmd.sidemove,    -25, 25)
        if move_ticks > 10 then move_ticks = 0 end
        if move_ticks < 6  then
            cmd.forwardmove = 0
            cmd.sidemove    = 0
        end
    end
end)
