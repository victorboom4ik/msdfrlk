--[[
    Show Anti-Aim Angles - rewritten
    Thirdperson: Lines only

    Angle sources:
      Real   = m_angAbsRotation.y + pose[11] body-yaw offset
      Fake   = m_angEyeAngles.y
      LBY    = m_flLowerBodyYawTarget
      Camera = client.camera_angles().y

    The values are sampled once per tick for stability; camera yaw is read
    every paint call because it is a render/view value.
]]

local client_set_event_callback = client.set_event_callback
local client_screen_size = client.screen_size
local client_eye_position = client.eye_position
local client_camera_angles = client.camera_angles
local client_world_to_screen = client.world_to_screen
local client_draw_line = client.draw_line
local client_draw_circle = client.draw_circle
local client_draw_text = client.draw_text
local client_get_cvar = client.get_cvar

local entity_get_local_player = entity.get_local_player
local entity_is_alive = entity.is_alive
local entity_get_prop = entity.get_prop

local ui_new_slider = ui.new_slider
local ui_new_color_picker = ui.new_color_picker
local ui_new_multiselect = ui.new_multiselect
local ui_get = ui.get
local ui_set_visible = ui.set_visible
local ui_set_callback = ui.set_callback

local math_abs = math.abs
local math_cos = math.cos
local math_floor = math.floor
local math_max = math.max
local math_min = math.min
local math_rad = math.rad
local math_sqrt = math.sqrt
local math_sin = math.sin

local globals_tickcount = globals.tickcount
local globals_realtime = globals.realtime

-- -------------------------------------------------------------------------
-- Config
-- -------------------------------------------------------------------------

local MIN_DISTANCE = 10
local MAX_DISTANCE = 100
local DEFAULT_DISTANCE = 32

local OUTLINE_R = 16
local OUTLINE_G = 16
local OUTLINE_B = 16
local OUTLINE_A = 220

local ENDPOINT_RADIUS = 2
local LABEL_OFFSET_X = 6
local LABEL_OFFSET_Y = 0

-- Small tolerance so a camera standing exactly on the first-person eye
-- position is never misclassified as thirdperson.
local FIRSTPERSON_DISTANCE = 10

local show_reference = ui_new_multiselect(
    "VISUALS", "Other ESP", "Show Anti-aimbot angles",
    {"Real", "Fake", "LBY", "Camera"}
)

local real_distance_reference = ui_new_slider(
    "VISUALS", "Other ESP", "Real Distance",
    MIN_DISTANCE, MAX_DISTANCE, DEFAULT_DISTANCE, true, "u"
)
local real_color_reference = ui_new_color_picker(
    "VISUALS", "Other ESP", "Real Color",
    28, 132, 255, 220
)

local fake_distance_reference = ui_new_slider(
    "VISUALS", "Other ESP", "Fake Distance",
    MIN_DISTANCE, MAX_DISTANCE, DEFAULT_DISTANCE, true, "u"
)
local fake_color_reference = ui_new_color_picker(
    "VISUALS", "Other ESP", "Fake Color",
    0, 164, 52, 220
)

local lby_distance_reference = ui_new_slider(
    "VISUALS", "Other ESP", "LBY Distance",
    MIN_DISTANCE, MAX_DISTANCE, DEFAULT_DISTANCE, true, "u"
)
local lby_color_reference = ui_new_color_picker(
    "VISUALS", "Other ESP", "LBY Color",
    255, 0, 0, 220
)

local camera_distance_reference = ui_new_slider(
    "VISUALS", "Other ESP", "Camera Distance",
    MIN_DISTANCE, MAX_DISTANCE, DEFAULT_DISTANCE, true, "u"
)
local camera_color_reference = ui_new_color_picker(
    "VISUALS", "Other ESP", "Camera Color",
    255, 255, 255, 220
)

-- -------------------------------------------------------------------------
-- Helpers
-- -------------------------------------------------------------------------

local function contains(list, wanted)
    for i = 1, #list do
        if list[i] == wanted then
            return true
        end
    end
    return false
end

local function is_valid_number(v)
    return v ~= nil
        and v == v
        and v ~= math.huge
        and v ~= -math.huge
end

local function clamp(v, lo, hi)
    return math_max(lo, math_min(hi, v))
end

-- Returns [-180, 180).
local function normalize_yaw(yaw)
    if not is_valid_number(yaw) then
        return nil
    end

    yaw = yaw % 360
    if yaw >= 180 then
        yaw = yaw - 360
    end

    return yaw
end

local function yaw_delta(a, b)
    a = normalize_yaw(a)
    b = normalize_yaw(b)
    if a == nil or b == nil then
        return nil
    end

    return normalize_yaw(a - b)
end

local function round(v)
    if v >= 0 then
        return math_floor(v + 0.5)
    end
    return math_floor(v - 0.5)
end

local function format_indicator(name, yaw, camera_yaw)
    local delta = yaw_delta(yaw, camera_yaw)
    if delta == nil then
        return name
    end

    delta = round(delta)
    if delta >= 0 then
        return string.format("%s +%d", name, delta)
    end

    return string.format("%s %d", name, delta)
end

-- -------------------------------------------------------------------------
-- Position / thirdperson detection
-- -------------------------------------------------------------------------

local function get_origin(ent)
    local x, y, z = entity_get_prop(ent, "m_vecAbsOrigin")

    if not is_valid_number(x) or not is_valid_number(y) or not is_valid_number(z) then
        x, y, z = entity_get_prop(ent, "m_vecOrigin")
    end

    if not is_valid_number(x) or not is_valid_number(y) or not is_valid_number(z) then
        return nil
    end

    return x, y, z
end

local function get_duck(ent)
    local duck = entity_get_prop(ent, "m_flDuckAmount")
    if not is_valid_number(duck) then
        return 0
    end

    return clamp(duck, 0, 1)
end

local function get_draw_origin_z(z, ent)
    -- m_vecAbsOrigin is the player's foot/base position.
    -- Keep the indicator anchored at the feet.
    return z + 1
end

local function get_camera_distance(ent)
    local eye_x, eye_y, eye_z = client_eye_position()
    local x, y, z = get_origin(ent)

    if not is_valid_number(eye_x) or
       not is_valid_number(eye_y) or
       not is_valid_number(eye_z) or
       x == nil then
        return nil
    end

    local dx = eye_x - x
    local dy = eye_y - y
    local dz = eye_z - z

    return math_sqrt(dx * dx + dy * dy + dz * dz)
end

local function is_thirdperson(ent)
    -- Keep the original geometric idea, but don't rely on a single
    -- world_to_screen test. In some camera states the projected point can
    -- legitimately disappear for one frame.
    local distance = get_camera_distance(ent)
    if distance ~= nil then
        local duck = get_duck(ent)
        local firstperson_eye_height = 64 - duck * 18

        if distance > math_max(FIRSTPERSON_DISTANCE, firstperson_eye_height + 18) then
            return true
        end
    end

    -- Optional cvar fallback. We only accept a positive ideal distance and
    -- the camera distance test above still has priority.
    local ideal_distance = tonumber(client_get_cvar("cam_idealdist"))
    if is_valid_number(ideal_distance) and ideal_distance > 20 then
        local view_pitch, view_yaw = client_camera_angles()
        if view_pitch ~= nil and view_yaw ~= nil and distance ~= nil then
            return distance > 20
        end
    end

    return false
end

-- -------------------------------------------------------------------------
-- Angle acquisition
-- -------------------------------------------------------------------------

local snapshot = {
    tick = -1,
    real = nil,
    fake = nil,
    lby = nil,
}

local function read_abs_yaw(ent)
    local _, yaw = entity_get_prop(ent, "m_angAbsRotation")
    yaw = normalize_yaw(yaw)
    if yaw ~= nil then
        return yaw
    end

    local _, fallback = entity_get_prop(ent, "m_angRotation")
    return normalize_yaw(fallback)
end

local function read_eye_yaw(ent)
    local _, yaw = entity_get_prop(ent, "m_angEyeAngles")
    return normalize_yaw(yaw)
end

local function read_lby_yaw(ent)
    return normalize_yaw(
        entity_get_prop(ent, "m_flLowerBodyYawTarget")
    )
end

local function read_real_yaw(ent)
    local abs_yaw = read_abs_yaw(ent)
    if abs_yaw == nil then
        return nil
    end

    -- Body yaw pose parameter is normalized 0..1 and maps to roughly
    -- -60..60 degrees. Clamp it so corrupted/transitional values cannot
    -- generate absurd indicator positions.
    local pose = entity_get_prop(ent, "m_flPoseParameter", 11)
    if not is_valid_number(pose) then
        return abs_yaw
    end

    pose = clamp(pose, 0, 1)
    local body_offset = pose * 120 - 60

    return normalize_yaw(abs_yaw + body_offset)
end

local function update_snapshot(ent, tick)
    if snapshot.tick == tick then
        return
    end

    snapshot.tick = tick
    snapshot.real = read_real_yaw(ent)
    snapshot.fake = read_eye_yaw(ent)
    snapshot.lby = read_lby_yaw(ent)
end

-- -------------------------------------------------------------------------
-- Rendering
-- -------------------------------------------------------------------------

local function draw_stroked_line(ctx, x1, y1, x2, y2, color, thickness)
    local dx = x2 - x1
    local dy = y2 - y1
    local len = math_sqrt(dx * dx + dy * dy)

    if len < 0.001 then
        return
    end

    thickness = clamp(thickness or 1, 1, 4)

    -- Perpendicular offset keeps line width consistent in all directions.
    local px = -dy / len
    local py = dx / len
    local half = (thickness - 1) * 0.5

    -- Outline.
    for offset = -(half + 1), (half + 1), 1 do
        local ox = px * offset
        local oy = py * offset

        client_draw_line(
            ctx,
            x1 + ox, y1 + oy,
            x2 + ox, y2 + oy,
            OUTLINE_R, OUTLINE_G, OUTLINE_B, OUTLINE_A
        )
    end

    -- Main line.
    for offset = -half, half, 1 do
        local ox = px * offset
        local oy = py * offset

        client_draw_line(
            ctx,
            x1 + ox, y1 + oy,
            x2 + ox, y2 + oy,
            color[1], color[2], color[3], color[4]
        )
    end
end

local function draw_angle(ctx, name, yaw, distance, ox, oy, oz, sx, sy, camera_yaw, color)
    yaw = normalize_yaw(yaw)
    if yaw == nil then
        return
    end

    distance = clamp(distance, MIN_DISTANCE, MAX_DISTANCE)

    local radians = math_rad(yaw)
    local target_x = ox + math_cos(radians) * distance
    local target_y = oy + math_sin(radians) * distance

    local tx, ty = client_world_to_screen(ctx, target_x, target_y, oz)
    if tx == nil or ty == nil then
        return
    end

    draw_stroked_line(
        ctx,
        sx, sy,
        tx, ty,
        color,
        1
    )

    -- Endpoint indicator + permanent text label.
    client_draw_circle(
        ctx,
        tx, ty,
        color[1], color[2], color[3], color[4],
        ENDPOINT_RADIUS,
        0, 1
    )

    client_draw_text(
        ctx,
        tx + LABEL_OFFSET_X,
        ty + LABEL_OFFSET_Y,
        color[1], color[2], color[3], color[4],
        "c-", 0,
        format_indicator(name, yaw, camera_yaw)
    )
end

-- -------------------------------------------------------------------------
-- UI state
-- -------------------------------------------------------------------------

local function update_visibility()
    local selected = ui_get(show_reference)

    ui_set_visible(real_distance_reference, contains(selected, "Real"))
    ui_set_visible(real_color_reference, contains(selected, "Real"))

    ui_set_visible(fake_distance_reference, contains(selected, "Fake"))
    ui_set_visible(fake_color_reference, contains(selected, "Fake"))

    ui_set_visible(lby_distance_reference, contains(selected, "LBY"))
    ui_set_visible(lby_color_reference, contains(selected, "LBY"))

    ui_set_visible(camera_distance_reference, contains(selected, "Camera"))
    ui_set_visible(camera_color_reference, contains(selected, "Camera"))
end

-- -------------------------------------------------------------------------
-- Paint
-- -------------------------------------------------------------------------

local function on_paint(ctx)
    local selected = ui_get(show_reference)
    if #selected == 0 then
        return
    end

    local local_player = entity_get_local_player()
    if local_player == nil or not entity_is_alive(local_player) then
        return
    end

    if not is_thirdperson(local_player) then
        return
    end

    local ox, oy, oz = get_origin(local_player)
    if ox == nil then
        return
    end

    oz = get_draw_origin_z(oz, local_player)

    local _, camera_yaw = client_camera_angles()
    camera_yaw = normalize_yaw(camera_yaw)
    if camera_yaw == nil then
        return
    end

    local sx, sy = client_world_to_screen(ctx, ox, oy, oz)
    if sx == nil or sy == nil then
        return
    end

    update_snapshot(local_player, globals_tickcount())

    if contains(selected, "Real") and snapshot.real ~= nil then
        draw_angle(
            ctx,
            "REAL",
            snapshot.real,
            ui_get(real_distance_reference),
            ox, oy, oz,
            sx, sy,
            camera_yaw,
            {ui_get(real_color_reference)}
        )
    end

    if contains(selected, "Fake") and snapshot.fake ~= nil then
        draw_angle(
            ctx,
            "FAKE",
            snapshot.fake,
            ui_get(fake_distance_reference),
            ox, oy, oz,
            sx, sy,
            camera_yaw,
            {ui_get(fake_color_reference)}
        )
    end

    if contains(selected, "LBY") and snapshot.lby ~= nil then
        draw_angle(
            ctx,
            "LBY",
            snapshot.lby,
            ui_get(lby_distance_reference),
            ox, oy, oz,
            sx, sy,
            camera_yaw,
            {ui_get(lby_color_reference)}
        )
    end

    if contains(selected, "Camera") then
        draw_angle(
            ctx,
            "CAM",
            camera_yaw,
            ui_get(camera_distance_reference),
            ox, oy, oz,
            sx, sy,
            camera_yaw,
            {ui_get(camera_color_reference)}
        )
    end

    -- Player-origin marker. This makes it obvious that the renderer is active
    -- even when a target line points outside the screen.
    client_draw_circle(
        ctx,
        sx, sy,
        17, 17, 17, 255,
        3, 0, 1
    )
end

update_visibility()
ui_set_callback(show_reference, update_visibility)
client_set_event_callback("paint", on_paint)
