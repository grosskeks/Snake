-- Serpent — classic snake, a pure-VISE phone app rendered INTO the handset.
--
-- Tile: a clone of a free stock app screen, allocated by phone_clone_pool
-- (FIFO queue across apps; lands at the next grid fill, then persists
-- across every phone open; live tiles are adopted on hot reload).
--
-- Open/close: detected the same tick via the phone's UIEVENTS channel
-- (ACTION_OPEN / ACTION_CLOSE / ACTION_BACK peeked before the stock
-- screen builds), with screen_state focus as corroboration.
--
-- Screen: raw script-sprite draws (own glyph-atlas text, no overlay
-- backend) painted into a render target linked onto the handset entity.
-- While ours is open, phone navigation controls are disabled every tick
-- and action messages are popped off the queue, so the stock screen
-- underneath stays inert. On close the handset's previous target is
-- restored and ours freed. Our label overrides the stock pill name.
--
-- Controls: arrows / D-pad = steer (first press starts), A/ENTER = start or
-- retry after game over, B/BACKSPACE = close. Closing the phone pauses the run.
-- Eat the red apple to grow; walls and your own tail end the run. Best
-- score persists in vise.storage ("best"); clone picks never persist.

local Glyphs = require("phone_glyphs")
local ClonePool = require("phone_clone_pool")

local W, H, RT_FORMAT, WARM = 690, 1206, 28, 3
local APP_ID = "serpent"
local APP_LABEL = "Serpent"
local ICON_PATH = "media/serpent.png"

-- Stock screens this app must never clone (the pool skips them):
local snapmatic = true
local camera = true
local waink = true -- ignored too; only set false when this screen is explicitly asked for

local function avoided_screens()
    local t = {}
    if snapmatic then table.insert(t, "snapmatic") end
    if camera then table.insert(t, "camera") end
    if waink then table.insert(t, "waink") end
    return t
end

-- Phone UI event protocol (build 1.0.2.1).
local CHANNEL = 0xC44A10D7
local MSG_FOCUS, MSG_ACTION = 0x984750E7, 0xB841988C
local ACTION_OPEN, ACTION_CLOSE, ACTION_BACK = 0xE15DE0A1, 0xDE4D21CB, 0x728E4B44
local FOCUS_KEPT = 0.5

-- Snake board geometry (surface pixels, y down). 17x17 like Google Snake.
local COLS, ROWS, CELL = 17, 17, 36
local BOARD_X, BOARD_Y = 39, 228
local BOARD_W, BOARD_H = COLS * CELL, ROWS * CELL
local STEP_START, STEP_MIN = 0.15, 0.09

local function stored(key, fallback)
    local v = vise.storage.get(key)
    if v == nil then return fallback end
    return v
end

local best = math.max(0, math.floor(tonumber(stored("best", 0)) or 0))


-- Mode/settings selection (persisted): 15 single modes + blender presets.
local SINGLE_MODES = { "classic", "borderless", "wall", "portal", "cheese", "twin", "winged", "yinyang", "key", "sokoban", "poison", "minesweeper", "statue", "light", "shield" }
local BLENDER_PRESETS = {
    { name = "DARK PORTALS", mods = { portal = true, light = true } },
    { name = "WRAP WALLS", mods = { borderless = true, wall = true } },
    { name = "GLASS CANNON", mods = { borderless = true, shield = true, poison = true } },
    { name = "CHAOS", mods = { borderless = true, wall = true, portal = true, light = true, shield = true, poison = true, cheese = true, winged = true } },
}
local MODE_OPTIONS = {}
for _, m in ipairs(SINGLE_MODES) do table.insert(MODE_OPTIONS, { mode = m }) end
for i in ipairs(BLENDER_PRESETS) do table.insert(MODE_OPTIONS, { mode = "blender", preset = i }) end
local APPLES_VALUES = { 1, 3, 5 }
local SPEED_NAMES = { "Slow", "Normal", "Fast" }
local SPEED_MULT = { 1.45, 1.0, 0.62 }
local MAP_NAMES = { "Small", "Normal", "Large" }
local MAP_SIZES = { 13, 17, 21 }
-- Original defaults every entry: Classic, 1 apple, Normal speed, Normal map.
-- Mode choices are made by the player in the menu/pause and never persisted.
local mode_opt_idx = 1
local apples_idx = 1
local speed_idx = 2
local map_idx = 2
local MODE = "classic"
local blender_preset = 1
local blender_mods = {}
local function apply_mode_option()
    local opt = MODE_OPTIONS[mode_opt_idx]
    MODE = opt.mode
    blender_preset = opt.preset or 1
    blender_mods = if opt.mode == "blender" then BLENDER_PRESETS[blender_preset].mods else {}
end
apply_mode_option()
local function has_feature(name)
    return MODE == name or blender_mods[name] == true
end
local function mode_display()
    if MODE == "blender" then return "BLENDER - " .. BLENDER_PRESETS[blender_preset].name end
    if MODE == "yinyang" then return "YIN YANG" end
    return string.upper(MODE)
end
local menu_sel = 1

local phone_app_id = nil
local icon_key = nil
local saved_clone = nil -- runtime only: the pool returns the claimed stock id
local overridden_label_hash = nil
local retry_left = 0.0
local said_offline = false

local in_ours = false
-- Snake state: "menu" (mode select), "ready" (parked/resumed), "playing", "over".
local snake = {}
local prev_snake = {} -- positions before the last step (paint interpolates between them)
local apples = {}
local walls = {}
local statues = {}
local mines = {}
local poisons = {}
local key_item = nil
local apple_locked = false
local box = nil
local target = nil
local mirror = { snake = {}, prev = {}, dir = { x = -1, y = 0 } }
local has_shield = false
local invuln_until = 0.0
local reversed_until = 0.0
local winged_t = 0.0
local wrapped_now = false
local teleported_now = false
local mirror_eat_at = -9.0
local dir = { x = 1, y = 0 }
local turn_queue = {}
local game_state = "ready"
local score = 0
local step_timer = 0.0
-- Juice: eat/death particle bursts, shockwave rings, score popups, screen shake.
local particles = {}
local popups = {}
local rings = {}
local shake_left, shake_dur, shake_mag = 0.0, 0.35, 0.0
-- Animation state: smoothed head turning, blink/tongue timers, eat & spawn times.
local head_ang = 0.0
local blink_next, blink_until = 3.0, 0.0
local tongue_next, tongue_until = 1.2, 0.0
local eat_at = -9.0
local food_born = 0.0
local disp_prog = 0.0
local pause_sel = 1
local menu_return = "none"
local menu_dirty = false
local nav_cooldown = 0.0
local focus_ours_at = nil
local grid_focus_tile = 0
local stock_focus_ticks = 0
local home_cleared_seen = nil

local function log(msg) vise.log("[Serpent] " .. msg) end
local function now() return vise.time.clock() end

local function phone_table()
    if type(vise.gameui) == "table" and type(vise.gameui.phone) == "table" then
        return vise.gameui.phone
    end
    return nil
end

local failures = {}
local function ncall(name, sig, ...)
    local res = table.pack(pcall(vise.native.call, name, sig, ...))
    if not res[1] then
        local key = name .. ": " .. tostring(res[2])
        if not failures[key] then
            failures[key] = true
            log(key)
        end
        return false
    end
    return true, table.unpack(res, 2, res.n)
end

if type(math.randomseed) == "function" then
    pcall(math.randomseed, math.floor(now() * 997) % 1000003)
end

local function play_sound(path)
    if type(vise.audio) == "table" and type(vise.audio.play) == "function" then
        pcall(vise.audio.play, path)
    end
end

-- Assigned after the colour constants below; snake_step/game_over call them.
local spawn_eat_fx, spawn_death_fx, spawn_turn_fx

local function cell_center(gx, gy)
    return BOARD_X + (gx - 1) * CELL + CELL / 2, BOARD_Y + (gy - 1) * CELL + CELL / 2
end

local function cell_in_list(list, x, y)
    for _, c in ipairs(list) do
        if c.x == x and c.y == y then return true end
    end
    return false
end

local function cell_taken(x, y)
    if cell_in_list(snake, x, y) or cell_in_list(mirror.snake, x, y) then return true end
    if cell_in_list(apples, x, y) or cell_in_list(poisons, x, y) then return true end
    if cell_in_list(walls, x, y) or cell_in_list(statues, x, y) or cell_in_list(mines, x, y) then return true end
    if key_item ~= nil and key_item.x == x and key_item.y == y then return true end
    if box ~= nil and box.x == x and box.y == y then return true end
    if target ~= nil and target.x == x and target.y == y then return true end
    return false
end

local function random_empty_cell(exclude_front)
    for _ = 1, 300 do
        local x, y = math.random(1, COLS), math.random(1, ROWS)
        local front = exclude_front and snake[1] ~= nil and x == snake[1].x + dir.x and y == snake[1].y + dir.y
        if not front and not cell_taken(x, y) then return { x = x, y = y } end
    end
    for y = 1, ROWS do
        for x = 1, COLS do
            local front = exclude_front and snake[1] ~= nil and x == snake[1].x + dir.x and y == snake[1].y + dir.y
            if not front and not cell_taken(x, y) then return { x = x, y = y } end
        end
    end
    return nil
end

local function apples_wanted()
    if MODE == "sokoban" then return 0 end
    if MODE == "key" then return 1 end
    if has_feature("portal") then return 2 end
    return APPLES_VALUES[apples_idx]
end

local function ensure_apples()
    while #apples < apples_wanted() do
        local c = random_empty_cell(false)
        if c == nil then break end
        table.insert(apples, { x = c.x, y = c.y, born = now() })
    end
    if MODE == "key" and key_item == nil then
        local k = random_empty_cell(false)
        if k ~= nil then key_item = k end
    end
end

local function spawn_poison()
    local c = random_empty_cell(false)
    if c ~= nil then table.insert(poisons, { x = c.x, y = c.y, born = now() }) end
end

local function reset_game()
    local cx, cy = math.ceil(COLS / 2), math.ceil(ROWS / 2)
    snake = { { x = cx, y = cy }, { x = cx - 1, y = cy }, { x = cx - 2, y = cy }, { x = cx - 3, y = cy } }
    prev_snake = {}
    for i, seg in ipairs(snake) do prev_snake[i] = { x = seg.x, y = seg.y } end
    head_ang = 0.0
    disp_prog = 0.0
    eat_at = -9.0
    dir = { x = 1, y = 0 }
    turn_queue = {}
    score = 0
    step_timer = 0.0
    particles, popups, rings = {}, {}, {}
    shake_left, shake_mag = 0.0, 0.0
    apples, walls, statues, mines, poisons = {}, {}, {}, {}, {}
    key_item, box, target = nil, nil, nil
    apple_locked = MODE == "key"
    has_shield = has_feature("shield")
    invuln_until = 0.0
    reversed_until = 0.0
    winged_t = 0.0
    wrapped_now, teleported_now = false, false
    mirror_eat_at = -9.0
    mirror.snake, mirror.prev, mirror.dir = {}, {}, { x = -1, y = 0 }
    if has_feature("yinyang") then
        local my = ROWS - cy + 1
        mirror.snake = { { x = COLS - 3, y = my }, { x = COLS - 2, y = my }, { x = COLS - 1, y = my }, { x = COLS, y = my } }
        for i, seg in ipairs(mirror.snake) do mirror.prev[i] = { x = seg.x, y = seg.y } end
    end
    ensure_apples()
    if MODE == "sokoban" then
        box = random_empty_cell(false)
        target = random_empty_cell(false)
    end
    if has_feature("poison") then
        spawn_poison()
        spawn_poison()
    end
end

local function game_over()
    if game_state == "over" then return end
    game_state = "over"
    if snake[1] ~= nil and spawn_death_fx ~= nil then spawn_death_fx(snake[1].x, snake[1].y) end
    play_sound("media/sounds/snake_die.wav")
    log("game over score=" .. tostring(score) .. " best=" .. tostring(best))
end

local function set_direction(dx, dy)
    if game_state == "over" then return end
    if now() < reversed_until then dx, dy = -dx, -dy end -- poison: inverted controls
    local ref = turn_queue[#turn_queue] or dir
    if dx == -ref.x and dy == -ref.y then return end -- no 180 into yourself
    if dx == ref.x and dy == ref.y then return end
    if #turn_queue < 3 then table.insert(turn_queue, { x = dx, y = dy }) end
    if game_state == "ready" then
        game_state = "playing"
        play_sound("media/sounds/snake_start.wav")
    end
end

-- Crash handling: shield consumes instead of dying (1s invulnerability);
-- during invulnerability crashes just cancel the move.
local function crash_now()
    if now() < invuln_until then return true end
    if has_shield then
        has_shield = false
        invuln_until = now() + 1
        turn_queue = {}
        if spawn_eat_fx ~= nil and snake[1] ~= nil then spawn_eat_fx(snake[1].x, snake[1].y) end
        log("shield consumed")
        return true
    end
    game_over()
    return true
end

local function remove_from(list, x, y)
    for i, c in ipairs(list) do
        if c.x == x and c.y == y then
            table.remove(list, i)
            return c
        end
    end
    return nil
end

local function mirror_step()
    if #mirror.snake == 0 then return end
    mirror.prev = {}
    for i, seg in ipairs(mirror.snake) do mirror.prev[i] = { x = seg.x, y = seg.y } end
    mirror.dir = { x = -dir.x, y = -dir.y }
    local head = mirror.snake[1]
    local nx, ny = head.x + mirror.dir.x, head.y + mirror.dir.y
    if nx < 1 or nx > COLS or ny < 1 or ny > ROWS then
        crash_now()
        return
    end
    local ate = nil
    for _, a in ipairs(apples) do
        if a.x == nx and a.y == ny then ate = a break end
    end
    local limit = if ate then #mirror.snake else #mirror.snake - 1
    for i = 1, limit do
        if mirror.snake[i].x == nx and mirror.snake[i].y == ny then
            crash_now()
            return
        end
    end
    for _, ps in ipairs(snake) do
        if ps.x == nx and ps.y == ny then
            crash_now()
            return
        end
    end
    table.insert(mirror.snake, 1, { x = nx, y = ny })
    if ate ~= nil then
        score += 1
        if score > best then
            best = score
            vise.storage.set("best", best)
        end
        mirror_eat_at = now()
        eat_at = now()
        play_sound("media/sounds/snake_eat.wav")
        if spawn_eat_fx ~= nil then spawn_eat_fx(nx, ny) end
        remove_from(apples, ate.x, ate.y)
        ensure_apples()
        if has_feature("shield") and score % 5 == 0 then has_shield = true end
    else
        table.remove(mirror.snake)
    end
end

local function snake_step()
    prev_snake = {}
    for i, seg in ipairs(snake) do prev_snake[i] = { x = seg.x, y = seg.y } end
    wrapped_now, teleported_now = false, false
    if #turn_queue > 0 then
        local nxt = table.remove(turn_queue, 1)
        if not (nxt.x == -dir.x and nxt.y == -dir.y) then
            if (nxt.x ~= dir.x or nxt.y ~= dir.y) and spawn_turn_fx ~= nil then
                spawn_turn_fx(snake[1].x, snake[1].y)
            end
            dir = nxt
        end
    end
    local head = snake[1]
    local nx, ny = head.x + dir.x, head.y + dir.y
    if has_feature("borderless") then
        local wx, wy = nx, ny
        if nx < 1 then nx = COLS elseif nx > COLS then nx = 1 end
        if ny < 1 then ny = ROWS elseif ny > ROWS then ny = 1 end
        if wx ~= nx or wy ~= ny then wrapped_now = true end
    elseif nx < 1 or nx > COLS or ny < 1 or ny > ROWS then
        crash_now()
        return
    end
    if cell_in_list(walls, nx, ny) or cell_in_list(statues, nx, ny) or cell_in_list(mines, nx, ny) then
        crash_now()
        return
    end
    local ate_apple = nil
    for _, a in ipairs(apples) do
        if a.x == nx and a.y == ny then ate_apple = a break end
    end
    local is_poison = cell_in_list(poisons, nx, ny)
    local is_key = key_item ~= nil and key_item.x == nx and key_item.y == ny
    local grow = false
    local sokoban_scored = false
    if MODE == "sokoban" and box ~= nil and nx == box.x and ny == box.y then
        local bx, by = nx + dir.x, ny + dir.y
        local blocked = bx < 1 or bx > COLS or by < 1 or by > ROWS
            or cell_in_list(walls, bx, by) or cell_in_list(statues, bx, by) or cell_in_list(mines, bx, by)
            or cell_in_list(apples, bx, by) or cell_in_list(poisons, bx, by)
            or (key_item ~= nil and key_item.x == bx and key_item.y == by)
            or cell_in_list(snake, bx, by) and not (bx == snake[#snake].x and by == snake[#snake].y)
        if blocked then return end -- box jammed: movement prevented this step
        box.x, box.y = bx, by
        if target ~= nil and bx == target.x and by == target.y then
            grow = true
            sokoban_scored = true
        end
    end
    local locked_apple = MODE == "key" and apple_locked
    local eating = (ate_apple ~= nil and not locked_apple) or grow
    local limit = if eating then #snake else #snake - 1 -- tail vacates unless growing
    for i = 1, limit do
        if has_feature("cheese") and i % 2 == 0 then
            -- hollow gap segment: safe to pass through (cheese mode)
        elseif snake[i].x == nx and snake[i].y == ny then
            crash_now()
            return
        end
    end
    if has_feature("yinyang") then
        for _, ms in ipairs(mirror.snake) do
            if ms.x == nx and ms.y == ny then
                crash_now()
                return
            end
        end
    end
    if is_poison then
        table.insert(snake, 1, { x = nx, y = ny })
        table.remove(snake)
        remove_from(poisons, nx, ny)
        spawn_poison()
        reversed_until = now() + 5
        eat_at = now()
        play_sound("media/sounds/snake_eat.wav")
        if spawn_eat_fx ~= nil then spawn_eat_fx(nx, ny) end
        log("poison: controls reversed 5s")
    elseif is_key then
        table.insert(snake, 1, { x = nx, y = ny })
        table.remove(snake)
        key_item = nil
        apple_locked = false
        eat_at = now()
        play_sound("media/sounds/snake_eat.wav")
        if spawn_eat_fx ~= nil then spawn_eat_fx(nx, ny) end
        log("key collected: apple unlocked")
    elseif ate_apple ~= nil and not locked_apple then
        local dest_x, dest_y = nx, ny
        local other_apple = nil
        if has_feature("portal") then
            for _, a in ipairs(apples) do
                if a ~= ate_apple then other_apple = a break end
            end
            if other_apple ~= nil then
                dest_x, dest_y = other_apple.x, other_apple.y
                teleported_now = true
            end
        end
        table.insert(snake, 1, { x = dest_x, y = dest_y })
        score += 1
        if score > best then
            best = score
            vise.storage.set("best", best)
        end
        play_sound("media/sounds/snake_eat.wav")
        eat_at = now()
        if spawn_eat_fx ~= nil then spawn_eat_fx(nx, ny) end
        remove_from(apples, ate_apple.x, ate_apple.y)
        if other_apple ~= nil then remove_from(apples, other_apple.x, other_apple.y) end
        if MODE == "key" then apple_locked = true end
        ensure_apples()
        if MODE == "twin" then
            local rev = {}
            for i = #snake, 1, -1 do rev[#rev + 1] = snake[i] end
            snake = rev
            local h, s2 = snake[1], snake[2]
            if s2 ~= nil then dir = { x = -(s2.x - h.x), y = -(s2.y - h.y) } end
            turn_queue = {}
            prev_snake = {}
            for i, seg in ipairs(snake) do prev_snake[i] = { x = seg.x, y = seg.y } end
            teleported_now = true
        end
        if has_feature("wall") then
            local wc = random_empty_cell(true)
            if wc ~= nil then table.insert(walls, wc) end
        end
        if has_feature("minesweeper") then
            local mc = random_empty_cell(false)
            if mc ~= nil then table.insert(mines, mc) end
        end
        if has_feature("statue") then
            for i = 1, math.min(4, #snake) do
                local s = snake[i]
                if not cell_in_list(statues, s.x, s.y) then
                    table.insert(statues, { x = s.x, y = s.y })
                end
            end
        end
        if has_feature("shield") and score % 5 == 0 then
            has_shield = true
            log("shield recharged")
        end
    else
        table.insert(snake, 1, { x = nx, y = ny })
        if not grow then table.remove(snake) end
        if sokoban_scored then
            score += 1
            if score > best then
                best = score
                vise.storage.set("best", best)
            end
            eat_at = now()
            play_sound("media/sounds/snake_eat.wav")
            if spawn_eat_fx ~= nil then spawn_eat_fx(box.x, box.y) end
            box = random_empty_cell(false)
            target = random_empty_cell(false)
            if has_feature("shield") and score % 5 == 0 then has_shield = true end
        end
    end
    if has_feature("yinyang") then mirror_step() end
end

local function step_interval_now()
    local base = math.max(STEP_MIN, STEP_START - math.floor(score / 5) * 0.008)
    return math.max(0.07, base * SPEED_MULT[speed_idx])
end

local function update_snake_anim(dt)
    local target = math.atan2(dir.y, dir.x)
    local delta = target - head_ang
    while delta > 3.14159265 do delta -= 6.2831853 end
    while delta < -3.14159265 do delta += 6.2831853 end
    head_ang += delta * math.clamp(dt * 14, 0, 1)
    local t = now()
    if t >= blink_next then
        blink_until = t + 0.12
        blink_next = t + 2.2 + math.random() * 2.6
    end
    if t >= tongue_next then
        tongue_until = t + 0.35
        tongue_next = t + 1.6 + math.random() * 2.4
    end
    local target_prog = (score % 5) / 5
    disp_prog += (target_prog - disp_prog) * math.clamp(dt * 6, 0, 1)
    if has_feature("winged") and game_state == "playing" then
        winged_t += dt
        while winged_t >= 0.9 do
            winged_t -= 0.9
            local dirs = { { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }
            for _, a in ipairs(apples) do
                local order = { 1, 2, 3, 4 }
                for j = 1, 4 do
                    local k = math.random(1, 4)
                    order[j], order[k] = order[k], order[j]
                end
                for _, oi in ipairs(order) do
                    local tx, ty = a.x + dirs[oi][1], a.y + dirs[oi][2]
                    if tx >= 1 and tx <= COLS and ty >= 1 and ty <= ROWS and not cell_taken(tx, ty) then
                        a.x, a.y = tx, ty
                        a.born = now()
                        break
                    end
                end
            end
        end
    end
end

local function snake_update(dt)
    if game_state ~= "playing" then return end
    step_timer += dt
    local guard = 0
    while game_state == "playing" and guard < 4 do
        local interval = step_interval_now()
        if step_timer < interval then break end
        step_timer -= interval
        guard += 1
        snake_step()
    end
end

local function apply_map_size(to_menu)
    COLS = MAP_SIZES[map_idx]
    ROWS = MAP_SIZES[map_idx]
    CELL = BOARD_W / COLS
    reset_game()
    game_state = if to_menu then "menu" else "ready"
end

apply_map_size(false)

-- Our name everywhere the stock screen would say its own: serve our label
-- under our hash, and override the cloned stock app's label hash.
local function apply_name_override()
    if type(vise.gameui) ~= "table" or not vise.gameui.available() then return end
    local mine = vise.joaat(APP_LABEL)
    pcall(vise.gameui.text_set, mine, APP_LABEL)
    if saved_clone == nil then return end
    local known_lh = ClonePool.label_hash_for(saved_clone)
    if known_lh ~= nil then
        pcall(vise.gameui.text_override, known_lh, APP_LABEL)
        overridden_label_hash = known_lh
        return
    end
    local ph = phone_table()
    if ph == nil then return end
    for _, get in ipairs({ ph.home_apps, ph.unlocked_apps }) do
        if type(get) == "function" then
            local ok, list = pcall(get)
            if ok and type(list) == "table" then
                for _, a in ipairs(list) do
                    if type(a) == "table" and not a.custom and type(a.label_hash) == "number"
                        and (a.id == saved_clone or a.tile_id == saved_clone) then
                        local lh = a.label_hash
                        if lh ~= 0 and lh ~= mine then
                            pcall(vise.gameui.text_override, lh, APP_LABEL)
                            overridden_label_hash = lh
                        end
                        return
                    end
                end
            end
        end
    end
end


-- ---------------- handset render target + raw sprite painting ----------------

local rt = { id = -1, was = -1, entity = nil, linked = false, drawn = 0 }
local relink_noted = false

local function locate_handset()
    local okp, ped = ncall("PLAYER::PLAYER_PED_ID", "->h")
    if not okp or type(ped) ~= "string" then return nil end
    local okm, model = ncall("MOBILE::_GET_MOBILE_PHONE_MODEL_FOR_PED", "h->u32", ped)
    if not okm or type(model) ~= "number" then return nil end
    for _, name in { "ENTITY::_GET_ENTITY_ATTACHED_TO_PED_RIGHT_HAND", "ENTITY::_GET_ENTITY_ATTACHED_TO_PED_LEFT_HAND" } do
        local ok, entity = ncall(name, "h->h", ped)
        if ok and type(entity) == "string" and vise.native.handle_valid(entity) then
            local ok2, m = ncall("ENTITY::GET_ENTITY_MODEL", "h->u32", entity)
            if ok2 and m == model then return entity end
        end
    end
    return nil
end

local function rt_detach()
    if rt.id >= 0 then
        if rt.linked and rt.entity ~= nil and vise.native.handle_valid(rt.entity) and rt.was >= 0 then
            ncall("GRAPHICS::_UPDATE_RENDER_TARGET_ON_ENTITY", "h,i32,i32->i32", rt.entity, 0, rt.was) -- vise-validate: ignore
        end
        ncall("GRAPHICS::_DEALLOCATE_RENDER_TARGET", "i32->", rt.id)
    end
    rt = { id = -1, was = -1, entity = nil, linked = false, drawn = 0 }
end

local function rt_attach()
    local entity = locate_handset()
    if entity == nil then return false end
    if rt.entity ~= nil and rt.entity ~= entity then
        rt_detach()
    end
    if rt.id < 0 then
        local ok, id = ncall("GRAPHICS::_ALLOCATE_RENDER_TARGET", "i32,i32,i32,b->i32", W, H, RT_FORMAT, false)
        if not ok or type(id) ~= "number" or id < 0 then return false end
        rt.id, rt.entity, rt.linked, rt.drawn = id, entity, false, 0
        local okw, was = ncall("HUD::_GET_ENTITY_RENDER_TARGET_ID", "h,i32->i32", entity, 0)
        rt.was = if okw and type(was) == "number" then was else -1
        log("allocated RT " .. tostring(rt.id) .. " was " .. tostring(rt.was))
    end
    rt.entity = entity
    return true
end

local pics = {}
local pics_loaded = false

local function load_pic(path, name)
    local g = vise.gameui
    if type(g) ~= "table" or g.picture_load == nil then return end
    local ok, key, err = pcall(g.picture_load, path, name)
    if ok and key then
        pics[name] = { key = tostring(key), hash = vise.joaat(name) }
    else
        log("picture " .. name .. " not loaded: " .. tostring(if ok then err else key))
    end
end

local function ensure_pics()
    if pics_loaded then return end
    pics_loaded = true
    load_pic("media/phone_px.png", "example_px")
    load_pic("media/phone_glyphs.png", "example_glyphs")
    load_pic("media/serpent_board13.png", "serpent_board13")
    load_pic("media/serpent_board.png", "serpent_board17")
    load_pic("media/serpent_board21.png", "serpent_board21")
    load_pic("media/serpent_mark.png", "serpent_mark")
    load_pic("media/serpent_disc.png", "serpent_disc")
    load_pic("media/serpent_head.png", "serpent_head")
    load_pic("media/serpent_head_open.png", "serpent_head_open")
    load_pic("media/serpent_head_blink.png", "serpent_head_blink")
    load_pic("media/serpent_dead.png", "serpent_dead")
    load_pic("media/serpent_apple.png", "serpent_apple")
end

local SPRITE_SIG = "u64,u32,f32,f32,f32,f32,f32,i32,i32,i32,i32,f32,f32,f32,f32->"

local function sprite(pic, x, y, w, h, c, u1, v1, u2, v2, rot)
    if pic == nil then return end
    ncall("GRAPHICS::_DRAW_SCRIPT_SPRITE_WITH_UV", SPRITE_SIG,
        pic.key, pic.hash, (x + w / 2) / W, (y + h / 2) / H, w / W, h / H, rot or 0.0,
        c[1], c[2], c[3], c[4] or 255, u1, v1, u2, v2)
end

-- Rotated sprites are rotated in normalised (anisotropic) space by the
-- engine, which squashes vertical travel to ~half thickness. Pre-compensate
-- the passed w/h by the axis lengths so physical size stays true at any angle.
local function aspect_dims(pw, ph, ang)
    local c, s = math.cos(ang), math.sin(ang)
    local lx = math.sqrt((W * c) ^ 2 + (H * s) ^ 2)
    local ly = math.sqrt((W * s) ^ 2 + (H * c) ^ 2)
    return pw * W / lx, ph * H / ly
end

local function rect(x, y, w, h, c)
    sprite(pics.example_px, x, y, w, h, c, 0.25, 0.25, 0.75, 0.75)
end

local function bordered_card(x, y, w, h, outline, fill)
    rect(x, y, w, h, outline)
    rect(x + 3, y + 3, w - 6, h - 6, fill)
end

local function text_width(s, face, size)
    local f = Glyphs.faces[face]
    if f == nil then return 0 end
    local total, last = 0, 0
    for i = 1, #s do
        local code = string.byte(s, i)
        local g = f.glyphs[code]
        if g ~= nil then
            total += g[7] + (f.kern[last * 65536 + code] or 0)
            last = code
        end
    end
    return total * size / f.px
end

local function text(x, y, s, face, size, c, align)
    local f = Glyphs.faces[face]
    local pic = pics.example_glyphs
    if f == nil or pic == nil then return end
    local scale = size / f.px
    local tw = text_width(s, face, size)
    local pen = if align == "right" then x - tw elseif align == "center" then x - tw / 2 else x
    local last = 0
    for i = 1, #s do
        local code = string.byte(s, i)
        local g = f.glyphs[code]
        if g ~= nil then
            pen += (f.kern[last * 65536 + code] or 0) * scale
            last = code
            if g[3] > 0 then
                sprite(pic, pen + g[5] * scale, y + g[6] * scale, g[3] * scale, g[4] * scale, c,
                    g[1] / Glyphs.width, g[2] / Glyphs.height, (g[1] + g[3]) / Glyphs.width, (g[2] + g[4]) / Glyphs.height)
            end
            pen += g[7] * scale
        end
    end
end

local WHITE = { 225, 225, 228, 255 }
local MUTED = { 161, 161, 170, 255 }
local DIM = { 113, 113, 122, 255 }
local BG = { 9, 9, 11, 255 }
local CARD = { 10, 10, 10, 255 }
local CARD_LINE = { 46, 46, 51, 255 }
local PANEL_LINE = { 39, 39, 42, 255 }
local STAT_BLUE = { 130, 160, 255, 255 }
local INK = { 12, 12, 16, 255 }
local ACCENT = { 52, 168, 92, 255 }
local BOARD_A = { 22, 36, 24, 255 }
local BOARD_B = { 29, 45, 31, 255 }
local SNAKE_HEAD = { 80, 205, 115, 255 }
local SNAKE_TAIL = { 16, 88, 48, 255 }
local FOOD = { 196, 38, 48, 255 }
local FOOD_LIGHT = { 232, 84, 94, 255 }
local FOOD_LEAF = { 60, 190, 90, 255 }
local STEM = { 96, 58, 32, 255 }
local SHADOW = { 2, 4, 4, 255 }
local SEG_HEAD = { 120, 255, 165, 255 } -- tints for the near-white segment/head textures
local SEG_TAIL = { 38, 158, 86, 255 }
local POP_YELLOW = { 255, 214, 90, 255 }
local GLOW_RED = { 96, 30, 36, 255 }

-- FX spawns (assigned to the forward-declared locals used by snake_step/game_over).
local function burst(gx, gy, n, colors, sp0, sp1, life0, life1, size0, size1, up)
    local cx, cy = cell_center(gx, gy)
    for _ = 1, n do
        local ang = math.random() * 6.2831853
        local sp = sp0 + math.random() * (sp1 - sp0)
        table.insert(particles, {
            x = cx, y = cy, vx = math.cos(ang) * sp, vy = math.sin(ang) * sp - (up or 0),
            t = 0, max = life0 + math.random() * (life1 - life0),
            size = size0 + math.random() * (size1 - size0),
            color = colors[math.random(1, #colors)],
        })
    end
end

spawn_eat_fx = function(gx, gy)
    burst(gx, gy, 16, { FOOD_LIGHT, POP_YELLOW, WHITE, SEG_HEAD }, 50, 190, 0.35, 0.6, 3, 7, 60)
    local cx, cy = cell_center(gx, gy)
    table.insert(rings, { x = cx, y = cy, t = 0, max = 0.38, color = FOOD_LIGHT })
    table.insert(popups, { x = cx, y = cy - 12, text = "+1", t = 0, max = 0.75 })
end

spawn_death_fx = function(gx, gy)
    burst(gx, gy, 24, { FOOD_LIGHT, FOOD, POP_YELLOW, SEG_HEAD }, 60, 240, 0.4, 0.8, 3, 8, 80)
    local cx, cy = cell_center(gx, gy)
    table.insert(rings, { x = cx, y = cy, t = 0, max = 0.5, color = FOOD_LIGHT })
    shake_left, shake_dur, shake_mag = 0.35, 0.35, 7
end

spawn_turn_fx = function(gx, gy)
    burst(gx, gy, 3, { SEG_HEAD }, 20, 60, 0.18, 0.3, 2, 4, 0)
end

local function update_fx(dt)
    for i = #particles, 1, -1 do
        local p = particles[i]
        p.t += dt
        if p.t >= p.max then
            table.remove(particles, i)
        else
            p.vy += 300 * dt
            p.x += p.vx * dt
            p.y += p.vy * dt
        end
    end
    for i = #popups, 1, -1 do
        popups[i].t += dt
        if popups[i].t >= popups[i].max then table.remove(popups, i) end
    end
    for i = #rings, 1, -1 do
        rings[i].t += dt
        if rings[i].t >= rings[i].max then table.remove(rings, i) end
    end
    shake_left = math.max(0, shake_left - dt)
end

local function blend(c1, c2, t)
    return {
        math.floor(c1[1] + (c2[1] - c1[1]) * t + 0.5),
        math.floor(c1[2] + (c2[2] - c1[2]) * t + 0.5),
        math.floor(c1[3] + (c2[3] - c1[3]) * t + 0.5),
        255,
    }
end

-- Rounded-corner blob from overlapping rects (no rotation needed).
local function blob(x, y, w, h, c)
    local r = math.min(w, h) * 0.24
    rect(x + r, y, w - 2 * r, h, c)
    rect(x, y + r, w, h - 2 * r, c)
    local cr = r * 0.72
    rect(x + 1, y + 1, cr, cr, c)
    rect(x + w - 1 - cr, y + 1, cr, cr, c)
    rect(x + 1, y + h - 1 - cr, cr, cr, c)
    rect(x + w - 1 - cr, y + h - 1 - cr, cr, cr, c)
end

local function dot(cx, cy, d, c)
    blob(cx - d / 2, cy - d / 2, d, d, c)
end

-- Rounded rect with explicit radius (disc corners): shadcn-style panels/buttons.
local function rounded_rect(x, y, w, h, r, c)
    rect(x + r, y, w - 2 * r, h, c)
    rect(x, y + r, w, h - 2 * r, c)
    if pics.serpent_disc ~= nil then
        for _, corner in ipairs({ { x + r, y + r }, { x + w - r, y + r }, { x + r, y + h - r }, { x + w - r, y + h - r } }) do
            sprite(pics.serpent_disc, corner[1] - r, corner[2] - r, r * 2, r * 2, c, 0, 0, 1, 1)
        end
    end
end

local function draw_apple(cx, cy, s)
    sprite(pics.example_px, cx - 1.5, cy - s * 0.62, 3, s * 0.34, STEM, 0.25, 0.25, 0.75, 0.75, 0.35)
    sprite(pics.example_px, cx + s * 0.05, cy - s * 0.68, s * 0.46, s * 0.24, FOOD_LEAF, 0.25, 0.25, 0.75, 0.75, -0.55)
    blob(cx - s / 2, cy - s * 0.42, s, s * 0.92, FOOD)
    dot(cx - s * 0.18, cy - s * 0.04, s * 0.18, WHITE)
end

-- Sections are pcall-guarded and submitted in priority order: the game caps
-- script sprites at 400/frame shared by all scripts, so the status card is
-- drawn BEFORE the (capped) snake/FX -- a long snake can no longer starve it.
local paint_ox, paint_oy = 0, 0

local function spark(x, y, d, c)
    rect(x - d / 2, y - d / 2, d, d, c)
end

local function try_section(name, fn)
    local ok, err = pcall(fn)
    if not ok then log("paint " .. name .. ": " .. tostring(err)) end
end

local function draw_fx()
    for _, r in ipairs(rings) do
        local fr = r.t / r.max
        local rad = 10 + 42 * fr
        local col = blend(r.color, BG, fr * 0.9)
        for k = 1, 12 do
            local a = (k / 12) * 6.2831853 + r.t * 3
            spark(r.x + paint_ox + math.cos(a) * rad, r.y + paint_oy + math.sin(a) * rad, 6 * (1 - fr) + 2, col)
        end
    end
    for _, p in ipairs(particles) do
        local fr = p.t / p.max
        spark(p.x + paint_ox, p.y + paint_oy, p.size * (1 - fr * 0.6), blend(p.color, BG, fr * 0.85))
    end
    for _, pp in ipairs(popups) do
        local fr = pp.t / pp.max
        text(pp.x + paint_ox, pp.y + paint_oy - 48 * fr, pp.text, "bold", 30, blend(WHITE, BG, fr * 0.9), "center")
    end
end

local function draw_background()
    rect(0, 0, W, H, BG)
    if pics.serpent_mark ~= nil then
        sprite(pics.serpent_mark, W - 106, 32, 74, 74, WHITE, 0, 0, 1, 1)
    end
    text(32, 58, "SERPENT", "semibold", 50, WHITE)
    rect(0, 142, W, 3, ACCENT)
    text(32, 162, "Score " .. tostring(score), "bold", 34, WHITE)
    text(W - 32, 168, "Best " .. tostring(best), "regular", 30, MUTED, "right")
end

local function draw_obstacles()
    local s = CELL - 4
    for _, wcell in ipairs(walls) do
        local cx, cy = cell_center(wcell.x, wcell.y)
        cx, cy = cx + paint_ox, cy + paint_oy
        rect(cx - s / 2, cy - s / 2, s, s, { 58, 58, 64, 255 })
        rect(cx - s / 2 + 5, cy - s / 2 + 5, s - 10, s - 10, { 38, 38, 44, 255 })
        rect(cx - s / 2 + 3, cy - s / 2 + 2, s - 6, 3, { 92, 92, 100, 255 })
    end
    for _, st in ipairs(statues) do
        local cx, cy = cell_center(st.x, st.y)
        cx, cy = cx + paint_ox, cy + paint_oy
        rect(cx - s / 2, cy - s / 2, s, s, { 108, 108, 114, 255 })
        rect(cx - s / 2, cy + s / 2 - 6, s, 5, { 74, 74, 80, 255 })
        rect(cx - 1, cy - s / 2 + 3, 3, s - 12, { 82, 82, 88, 255 })
    end
    if has_feature("minesweeper") and #mines > 0 then
        local counts = {}
        for _, m in ipairs(mines) do
            for ddy = -1, 1 do
                for ddx = -1, 1 do
                    if ddx ~= 0 or ddy ~= 0 then
                        local kx, ky = m.x + ddx, m.y + ddy
                        if kx >= 1 and kx <= COLS and ky >= 1 and ky <= ROWS and not cell_in_list(mines, kx, ky) then
                            local key = ky * 1000 + kx
                            counts[key] = (counts[key] or 0) + 1
                        end
                    end
                end
            end
        end
        local shades = { { 150, 150, 158, 255 }, { 185, 185, 192, 255 }, { 220, 220, 226, 255 }, { 255, 255, 255, 255 } }
        for key, n in pairs(counts) do
            local kx, ky = key % 1000, math.floor(key / 1000)
            local cx, cy = cell_center(kx, ky)
            text(cx + paint_ox, cy + paint_oy - 8, tostring(n), "bold", 16, shades[math.min(n, 4)], "center")
        end
    end
    for _, m in ipairs(mines) do
        local cx, cy = cell_center(m.x, m.y)
        cx, cy = cx + paint_ox, cy + paint_oy
        if pics.serpent_disc ~= nil then
            sprite(pics.serpent_disc, cx - 10, cy - 10, 20, 20, { 28, 28, 34, 255 }, 0, 0, 1, 1)
            sprite(pics.serpent_disc, cx - 3, cy - 3, 6, 6, { 210, 210, 216, 255 }, 0, 0, 1, 1)
        end
        rect(cx - 2, cy - 15, 4, 6, { 28, 28, 34, 255 })
        rect(cx - 2, cy + 9, 4, 6, { 28, 28, 34, 255 })
        rect(cx - 15, cy - 2, 6, 4, { 28, 28, 34, 255 })
        rect(cx + 9, cy - 2, 6, 4, { 28, 28, 34, 255 })
    end
end

local function draw_board()
    rect(BOARD_X - 1 + paint_ox, BOARD_Y + 5 + paint_oy, BOARD_W + 14, BOARD_H + 14, SHADOW)
    local rim_col = if game_state == "over" then blend(FOOD_LIGHT, ACCENT, 0.35 + 0.3 * math.sin(now() * 6)) else ACCENT
    rect(BOARD_X - 7 + paint_ox, BOARD_Y - 7 + paint_oy, BOARD_W + 14, BOARD_H + 14, rim_col)
    local board_pic = pics.serpent_board17
    if COLS == 13 then board_pic = pics.serpent_board13 elseif COLS == 21 then board_pic = pics.serpent_board21 end
    if board_pic ~= nil then
        sprite(board_pic, BOARD_X + paint_ox, BOARD_Y + paint_oy, BOARD_W, BOARD_H, WHITE, 0, 0, 1, 1)
    else
        for cy = 1, ROWS do
            for cx = 1, COLS do
                local c = if (cx + cy) % 2 == 0 then BOARD_A else BOARD_B
                rect(BOARD_X + paint_ox + (cx - 1) * CELL + 1, BOARD_Y + paint_oy + (cy - 1) * CELL + 1, CELL - 2, CELL - 2, c)
            end
        end
    end
    draw_obstacles()
end

local function draw_status()
    -- Black-and-white animated panel: pulsing state dot, heading readout,
    -- score/length/best stats (score pops on eat), speed progress track with
    -- moving shimmer, and a direction-pad indicator that follows your heading.
    local sy = BOARD_Y + BOARD_H + 20
    local ph = 284
    local t = now()
    if game_state == "menu" then
        rounded_rect(28, sy, W - 56, ph, 16, CARD_LINE)
        rounded_rect(30, sy + 2, W - 60, ph - 4, 14, CARD)
        local mr = 8 + 2 * math.sin(t * 6)
        if pics.serpent_disc ~= nil then
            sprite(pics.serpent_disc, 58 - mr, sy + 30 - mr, mr * 2, mr * 2, WHITE, 0, 0, 1, 1)
        end
        text(74, sy + 21, "MODE SELECT", "semibold", 18, MUTED)
        text(W - 48, sy + 21, tostring(COLS) .. " x " .. tostring(ROWS), "semibold", 18, MUTED, "right")
        rect(48, sy + 48, W - 96, 1, PANEL_LINE)
        local rows = {
            { "MODE", mode_display() },
            { "APPLES", tostring(APPLES_VALUES[apples_idx]) },
            { "SPEED", SPEED_NAMES[speed_idx] },
            { "MAP SIZE", MAP_NAMES[map_idx] .. " " .. tostring(MAP_SIZES[map_idx]) .. "x" .. tostring(MAP_SIZES[map_idx]) },
        }
        for i, row in ipairs(rows) do
            local ry = sy + 60 + (i - 1) * 48
            if i == menu_sel then
                rounded_rect(44, ry, W - 88, 42, 10, WHITE)
                text(64, ry + 11, row[1], "semibold", 20, INK)
                text(W - 64, ry + 11, row[2], "semibold", 20, INK, "right")
            else
                text(64, ry + 11, row[1], "semibold", 20, MUTED)
                text(W - 64, ry + 11, row[2], "regular", 20, WHITE, "right")
            end
        end
        text(W / 2, sy + 258, "UP/DOWN SELECT - LEFT/RIGHT CHANGE - A START", "regular", 16, DIM, "center")
        return
    end
    if game_state == "paused" then
        rounded_rect(28, sy, W - 56, ph, 16, CARD_LINE)
        rounded_rect(30, sy + 2, W - 60, ph - 4, 14, CARD)
        local mr = 8 + 2 * math.sin(t * 6)
        if pics.serpent_disc ~= nil then
            sprite(pics.serpent_disc, 58 - mr, sy + 30 - mr, mr * 2, mr * 2, WHITE, 0, 0, 1, 1)
        end
        text(74, sy + 21, "PAUSED", "semibold", 18, MUTED)
        text(W - 48, sy + 21, mode_display(), "semibold", 18, MUTED, "right")
        rect(48, sy + 48, W - 96, 1, PANEL_LINE)
        local items = { "RESUME", "RESTART", "MODES", "QUIT" }
        for i, label in ipairs(items) do
            local ry = sy + 60 + (i - 1) * 48
            if i == pause_sel then
                rounded_rect(44, ry, W - 88, 42, 10, WHITE)
                text(64, ry + 11, label, "semibold", 20, INK)
            else
                text(64, ry + 11, label, "semibold", 20, MUTED)
            end
        end
        text(W / 2, sy + 258, "UP/DOWN SELECT - A CONFIRM - SPACE/Y RESUME", "regular", 16, DIM, "center")
        return
    end
    local border_col = CARD_LINE
    if game_state == "over" then
        border_col = blend(WHITE, CARD_LINE, 0.5 + 0.5 * math.sin(t * 8))
    end
    rounded_rect(28, sy, W - 56, ph, 16, border_col)
    rounded_rect(30, sy + 2, W - 60, ph - 4, 14, CARD)
    -- top row: state dot + label (left), heading word (right)
    local dot_r = 8
    local dot_col = WHITE
    if game_state == "playing" then
        dot_r = 8 + 2.5 * math.sin(t * 6)
        dot_col = blend(WHITE, MUTED, 0.5 - 0.5 * math.sin(t * 6))
    elseif game_state == "over" and math.sin(t * 10) > 0 then
        dot_col = MUTED
    end
    if pics.serpent_disc ~= nil then
        sprite(pics.serpent_disc, 58 - dot_r, sy + 30 - dot_r, dot_r * 2, dot_r * 2, dot_col, 0, 0, 1, 1)
    end
    local state_label = if game_state == "over" then "GAME OVER" elseif game_state == "playing" then "PLAYING" else "READY"
    text(74, sy + 21, state_label, "semibold", 18, MUTED)
    local dir_word = if dir.x == 1 then "RIGHT" elseif dir.x == -1 then "LEFT" elseif dir.y == -1 then "UP" else "DOWN"
    if t < reversed_until then
        if math.sin(t * 10) > -0.3 then
            text(W - 48, sy + 21, "REVERSED!", "semibold", 18, WHITE, "right")
        end
    else
        text(W - 48, sy + 21, "HEADING " .. dir_word, "semibold", 18, MUTED, "right")
    end
    -- stats row
    local popf = math.clamp(1 - (t - eat_at) / 0.25, 0, 1)
    local stats = {
        { "S C O R E", tostring(score), 42 * (1 + 0.3 * popf) },
        { "L E N G T H", tostring(#snake), 42 },
        { "B E S T", tostring(best), 42 },
    }
    for i, col in ipairs(stats) do
        local cx = W * (i - 0.5) / 3
        text(cx, sy + 58, col[1], "semibold", 20, MUTED, "center")
        text(cx, sy + 88, col[2], "bold", col[3], WHITE, "center")
    end
    rect(W / 3, sy + 58, 1, 76, PANEL_LINE)
    rect(2 * W / 3, sy + 58, 1, 76, PANEL_LINE)
    rect(48, sy + 146, W - 96, 1, PANEL_LINE)
    -- speed progress track with moving shimmer segment
    local track_x, track_w = 48, W - 96
    rect(track_x, sy + 162, track_w, 6, PANEL_LINE)
    local sh_x = track_x + ((t * 140) % (track_w + 120)) - 60
    local sh_lo = math.max(sh_x, track_x)
    local sh_hi = math.min(sh_x + 50, track_x + track_w)
    if sh_hi > sh_lo then rect(sh_lo, sy + 162, sh_hi - sh_lo, 6, { 95, 95, 102, 255 }) end
    if disp_prog > 0.01 then rect(track_x, sy + 162, track_w * disp_prog, 6, WHITE) end
    if t < reversed_until then
        text(W / 2, sy + 176, "CONTROLS REVERSED - " .. tostring(math.ceil(reversed_until - t)) .. "S", "regular", 16, WHITE, "center")
    else
        text(W / 2, sy + 176, "SPEED UP EVERY 5 APPLES", "regular", 16, DIM, "center")
    end
    -- direction pad indicator (dot follows smoothed heading) + state lines
    rounded_rect(48, sy + 206, 44, 52, 10, CARD_LINE)
    rounded_rect(50, sy + 208, 40, 48, 9, CARD)
    local dcx, dcy = 70 + math.cos(head_ang) * 13, sy + 232 + math.sin(head_ang) * 13
    if pics.serpent_disc ~= nil then
        sprite(pics.serpent_disc, dcx - 5, dcy - 5, 10, 10, WHITE, 0, 0, 1, 1)
        sprite(pics.serpent_disc, 70 - 2, sy + 232 - 2, 4, 4, DIM, 0, 0, 1, 1)
    end
    if game_state == "over" then
        text(112, sy + 210, "Press A to retry", "semibold", 22, WHITE)
        text(112, sy + 238, "B mode select", "regular", 20, MUTED)
    elseif game_state == "ready" then
        text(112, sy + 210, "Press a direction", "semibold", 22, WHITE)
        text(112, sy + 238, "First steer starts the run", "regular", 20, MUTED)
    else
        text(112, sy + 210, "Steer with arrows / d-pad", "semibold", 22, WHITE)
        text(112, sy + 238, "Eat apples to grow", "regular", 20, MUTED)
    end
    -- Visible CHANGE MODE affordance (TAB / pad Square-X opens mode select).
    rounded_rect(W - 48 - 176, sy + 212, 176, 36, 10, CARD_LINE)
    rounded_rect(W - 48 - 174, sy + 214, 172, 32, 9, CARD)
    text(W - 48 - 88, sy + 221, "CHANGE MODE", "semibold", 18, WHITE, "center")
end

local function draw_lock_overlay(cx, cy)
    for _, corner in ipairs({ { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, 1 } }) do
        local hx, hy = cx + corner[1] * 20, cy + corner[2] * 20
        rect(hx - 10, hy - 2, 20, 4, WHITE)
        rect(hx - 2, hy - 10, 4, 20, WHITE)
    end
    rect(cx - 7, cy - 19, 14, 11, { 205, 205, 210, 255 })
    if pics.serpent_disc ~= nil then
        sprite(pics.serpent_disc, cx - 2, cy - 16, 4, 4, INK, 0, 0, 1, 1)
    end
end

local function draw_key_item(cx, cy)
    local gold = POP_YELLOW
    if pics.example_px ~= nil then
        sprite(pics.example_px, cx + 1, cy + 1, 22, 5, gold, 0.25, 0.25, 0.75, 0.75, 0.78)
        sprite(pics.example_px, cx + 10, cy + 13, 9, 4, gold, 0.25, 0.25, 0.75, 0.75, 0.78)
    end
    if pics.serpent_disc ~= nil then
        sprite(pics.serpent_disc, cx - 16, cy - 14, 20, 20, gold, 0, 0, 1, 1)
        sprite(pics.serpent_disc, cx - 10, cy - 8, 8, 8, { 24, 28, 24, 255 }, 0, 0, 1, 1)
    end
end

local function draw_box_item(cx, cy)
    local s = CELL - 6
    rounded_rect(cx - s / 2, cy - s / 2, s, s, 5, { 105, 70, 38, 255 })
    rounded_rect(cx - s / 2 + 3, cy - s / 2 + 3, s - 6, s - 6, 4, { 160, 115, 68, 255 })
    if pics.example_px ~= nil then
        local dlen = s * 1.3
        sprite(pics.example_px, cx - dlen / 2, cy - 2.5, dlen, 5, { 105, 70, 38, 255 }, 0.25, 0.25, 0.75, 0.75, 0.785)
        sprite(pics.example_px, cx - dlen / 2, cy - 2.5, dlen, 5, { 105, 70, 38, 255 }, 0.25, 0.25, 0.75, 0.75, -0.785)
    end
end

local function draw_target_item(cx, cy)
    local col = { 110, 230, 140, 255 }
    for _, corner in ipairs({ { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, 1 } }) do
        local hx, hy = cx + corner[1] * 15, cy + corner[2] * 15
        rect(hx - 8, hy - 2, 16, 4, col)
        rect(hx - 2, hy - 8, 4, 16, col)
    end
    if pics.serpent_disc ~= nil then
        sprite(pics.serpent_disc, cx - 3, cy - 3, 6, 6, col, 0, 0, 1, 1)
    end
end

local function draw_one_apple(a, tint, glow_col)
    local cx, cy = cell_center(a.x, a.y)
    cx, cy = cx + paint_ox, cy + paint_oy
    local pulse = 1 + math.sin(now() * 5) * 0.05
    local age = math.clamp((now() - a.born) / 0.28, 0, 1)
    local pop = math.max(0.001, 1 + 2.70158 * (age - 1) ^ 3 + 1.70158 * (age - 1) ^ 2) -- easeOutBack spawn
    rect(cx - 11, cy + 13, 22, 5, SHADOW)
    dot(cx, cy, 48 * pulse, glow_col)
    if pics.serpent_apple ~= nil then
        local s = 42 * pulse * pop
        sprite(pics.serpent_apple, cx - s / 2, cy - s / 2, s, s, tint, 0, 0, 1, 1, math.sin(now() * 2.3) * 0.08)
    else
        draw_apple(cx, cy, 30 * pulse * pop)
    end
    return cx, cy
end

local function draw_food()
    for _, a in ipairs(apples) do
        local cx, cy = draw_one_apple(a, WHITE, GLOW_RED)
        if MODE == "key" and apple_locked then draw_lock_overlay(cx, cy) end
    end
    for _, p in ipairs(poisons) do
        draw_one_apple(p, { 205, 130, 255, 255 }, { 70, 30, 90, 255 })
    end
    if key_item ~= nil then
        local cx, cy = cell_center(key_item.x, key_item.y)
        draw_key_item(cx + paint_ox, cy + paint_oy)
    end
    if MODE == "sokoban" then
        if target ~= nil then
            local cx, cy = cell_center(target.x, target.y)
            draw_target_item(cx + paint_ox, cy + paint_oy)
        end
        if box ~= nil then
            local cx, cy = cell_center(box.x, box.y)
            draw_box_item(cx + paint_ox, cy + paint_oy)
        end
    end
end

-- Grid-path samples for a snake (cells + previous cells = Manhattan
-- polyline, sharp corners at cell centres). break_first zeroes the first
-- segment (wrap/teleport: head jumps straight to its destination cell).
local function make_path_samples(cells, prev_cells, frac01, break_first)
    local verts = {}
    local function vpush(gx, gy)
        local vx, vy = cell_center(gx, gy)
        vx += paint_ox
        vy += paint_oy
        local last = verts[#verts]
        if last == nil or last.x ~= vx or last.y ~= vy then table.insert(verts, { x = vx, y = vy }) end
    end
    vpush(cells[1].x, cells[1].y)
    for _, seg in ipairs(prev_cells) do vpush(seg.x, seg.y) end
    if #verts < 2 then verts[2] = { x = verts[1].x + dir.x * CELL, y = verts[1].y + dir.y * CELL } end
    local cum = { 0 }
    for i = 2, #verts do
        local d = math.sqrt((verts[i].x - verts[i - 1].x) ^ 2 + (verts[i].y - verts[i - 1].y) ^ 2)
        if break_first and i == 2 then d = 0 end
        cum[i] = cum[i - 1] + d
    end
    local total = cum[#cum]
    local s_head = if break_first then 0 else (1 - frac01) * CELL
    local s_end = s_head + (#cells - 1) * CELL + CELL / 2
    local function walk(s)
        if s >= total then
            local a, b = verts[#verts - 1], verts[#verts]
            local ddx, ddy = b.x - a.x, b.y - a.y
            local len = math.sqrt(ddx * ddx + ddy * ddy)
            if len < 0.01 then ddx, ddy, len = dir.x, dir.y, 1 end
            return b.x + ddx / len * (s - total), b.y + ddy / len * (s - total), math.atan2(ddy, ddx)
        end
        local i = 2
        while i <= #verts and cum[i] <= s do i += 1 end
        i -= 1
        if i < 1 then i = 1 end
        local a, b = verts[i], verts[i + 1]
        local seglen = cum[i + 1] - cum[i]
        local t = if seglen > 0 then (s - cum[i]) / seglen else 0
        return a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, math.atan2(b.y - a.y, b.x - a.x)
    end
    local hx0, hy0 = walk(s_head)
    local spacing = math.max(4, (s_end - s_head) / 200)
    local samples = {}
    local s = s_head
    while s < s_end do
        local sx, sy, sang = walk(s)
        table.insert(samples, { x = sx, y = sy, ang = sang, s = s })
        s += spacing
    end
    local ex, ey, eang = walk(s_end)
    table.insert(samples, { x = ex, y = ey, ang = eang, s = s_end })
    return samples, s_head, s_end, { x = hx0, y = hy0 }, spacing, verts
end

local function draw_snake()
    if #snake == 0 then return end
    local interval = step_interval_now()
    local f = if game_state == "playing" then math.clamp(step_timer / interval, 0, 1) else 1
    local samples, s_head, s_end, hpt, spacing, verts = make_path_samples(snake, prev_snake, f, wrapped_now or teleported_now)
    local dx, dy = dir.x, dir.y
    local playing = game_state == "playing"
    for si = #samples, 1, -1 do
        local smp = samples[si]
        if (smp.s - s_head) > 8 then -- tube runs under the head (connected neck)
            local width = CELL - 2
            if playing and (s_end - smp.s) < CELL then
                width *= 0.45 + 0.55 * math.clamp((now() - eat_at) / 0.18, 0, 1) -- tail grows in
            end
            local tint = if game_state == "over" then { 105, 114, 140, 255 } else { 74, 104, 232, 255 } -- flat photo blue
            if pics.example_px ~= nil then
                -- Short rotated plain rects (ui_kit line technique): opaque
                -- same-tint overlaps are seamless -- no sprite edges at all.
                local pw, ph = aspect_dims(spacing + 10, width, smp.ang)
                sprite(pics.example_px, smp.x - pw / 2, smp.y - ph / 2, pw, ph, tint, 0.25, 0.25, 0.75, 0.75, smp.ang)
            else
                spark(smp.x, smp.y, width, blend(SNAKE_HEAD, SNAKE_TAIL, 0.3))
            end
        end
    end
    if pics.serpent_disc ~= nil and #samples > 0 then
        local tail_smp = samples[#samples]
        local tw = CELL - 2
        if playing then tw *= 0.45 + 0.55 * math.clamp((now() - eat_at) / 0.18, 0, 1) end
        local tail_tint = if game_state == "over" then { 105, 114, 140, 255 } else { 74, 104, 232, 255 }
        sprite(pics.serpent_disc, tail_smp.x - tw / 2, tail_smp.y - tw / 2, tw, tw, tail_tint, 0, 0, 1, 1)
    end
    for vi = 2, #verts - 1 do
        local a, b, c = verts[vi - 1], verts[vi], verts[vi + 1]
        local cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
        if cross ~= 0 and pics.serpent_disc ~= nil then
            sprite(pics.serpent_disc, b.x - (CELL - 2) / 2, b.y - (CELL - 2) / 2, CELL - 2, CELL - 2, if game_state == "over" then { 105, 114, 140, 255 } else { 74, 104, 232, 255 }, 0, 0, 1, 1)
        end
    end
    -- Mirror snake (yinyang): grey tube + head, shares score/apples.
    if has_feature("yinyang") and #mirror.snake > 0 then
        local msamples, ms_head, ms_end, mhpt, mspacing, mverts = make_path_samples(mirror.snake, mirror.prev, f, false)
        for si = #msamples, 1, -1 do
            local smp = msamples[si]
            if (smp.s - ms_head) > 8 then
                local width = CELL - 2
                if playing and (ms_end - smp.s) < CELL then
                    width *= 0.45 + 0.55 * math.clamp((now() - mirror_eat_at) / 0.18, 0, 1)
                end
                if pics.example_px ~= nil then
                    local pw, ph = aspect_dims(mspacing + 10, width, smp.ang)
                    sprite(pics.example_px, smp.x - pw / 2, smp.y - ph / 2, pw, ph, { 205, 208, 215, 255 }, 0.25, 0.25, 0.75, 0.75, smp.ang)
                else
                    spark(smp.x, smp.y, width, { 205, 208, 215, 255 })
                end
            end
        end
        for vi = 2, #mverts - 1 do
            local a, b, c = mverts[vi - 1], mverts[vi], mverts[vi + 1]
            local cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if cross ~= 0 and pics.serpent_disc ~= nil then
                sprite(pics.serpent_disc, b.x - (CELL - 2) / 2, b.y - (CELL - 2) / 2, CELL - 2, CELL - 2, { 205, 208, 215, 255 }, 0, 0, 1, 1)
            end
        end
        local mang = head_ang + math.pi
        local msz = CELL + 8
        if pics.serpent_head ~= nil then
            local mcw, mch = aspect_dims(msz, msz, mang)
            sprite(pics.serpent_head, mhpt.x - math.cos(mang) * 4 - mcw / 2, mhpt.y - math.sin(mang) * 4 - mch / 2, mcw, mch, { 190, 195, 205, 255 }, 0, 0, 1, 1, mang)
        elseif pics.serpent_disc ~= nil then
            sprite(pics.serpent_disc, mhpt.x - (CELL + 2) / 2, mhpt.y - (CELL + 2) / 2, CELL + 2, CELL + 2, { 205, 208, 215, 255 }, 0, 0, 1, 1)
        end
    end
    -- Head: round front face, smoothly turning; mouth opens near food/on eat,
    -- blinks, tongue flicks when the mouth is closed.
    local hdx, hdy = math.cos(head_ang), math.sin(head_ang)
    local mouth_open = false
    if playing then
        if now() - eat_at < 0.3 then
            mouth_open = true
        else
            for _, a in ipairs(apples) do
                local fx, fy = cell_center(a.x, a.y)
                local ddx, ddy = hpt.x - (fx + paint_ox), hpt.y - (fy + paint_oy)
                if math.sqrt(ddx * ddx + ddy * ddy) < CELL * 2.3 then mouth_open = true end
            end
        end
    end
    local head_pic = pics.serpent_head
    if game_state == "over" then
        head_pic = pics.serpent_dead or head_pic
    elseif mouth_open and pics.serpent_head_open ~= nil then
        head_pic = pics.serpent_head_open
    elseif now() < blink_until and pics.serpent_head_blink ~= nil then
        head_pic = pics.serpent_head_blink
    end
    if head_pic ~= nil then
        local sz = CELL + 8
        local ga = now() - eat_at
        if ga < 0.25 then sz *= 1 + 0.16 * (1 - math.max(ga, 0) / 0.25) end
        if has_shield and pics.serpent_disc ~= nil then
            local gs = sz + 18 + 3 * math.sin(now() * 6)
            sprite(pics.serpent_disc, hpt.x - hdx * 4 - gs / 2, hpt.y - hdy * 4 - gs / 2, gs, gs, { 140, 200, 255, 110 }, 0, 0, 1, 1)
        end
        local head_tint = WHITE
        if now() < invuln_until and math.sin(now() * 18) > 0 then head_tint = { 170, 170, 175, 255 } end
        local cw, ch = aspect_dims(sz, sz, head_ang)
        sprite(head_pic, hpt.x - hdx * 4 - cw / 2, hpt.y - hdy * 4 - ch / 2, cw, ch, head_tint, 0, 0, 1, 1, head_ang)
        if playing and not mouth_open and now() < tongue_until and pics.example_px ~= nil then
            local fx0 = hpt.x + hdx * (sz * 0.42 - 4)
            local fy0 = hpt.y + hdy * (sz * 0.42 - 4)
            local tw, th = aspect_dims(16, 3.5, head_ang)
            sprite(pics.example_px, fx0 + hdx * 7 - tw / 2, fy0 + hdy * 7 - th / 2, tw, th, FOOD_LIGHT, 0.25, 0.25, 0.75, 0.75, head_ang)
            for _, s in ipairs({ -1, 1 }) do
                local cx2 = fx0 + hdx * 17 - hdy * s * 3.5
                local cy2 = fy0 + hdy * 17 + hdx * s * 3.5
                sprite(pics.example_px, cx2 + math.cos(head_ang + s * 0.55) * 4 - 5, cy2 + math.sin(head_ang + s * 0.55) * 4 - 1.25, 10, 2.5, FOOD_LIGHT, 0.25, 0.25, 0.75, 0.75, head_ang + s * 0.55)
            end
        end
    else
        dot(hpt.x, hpt.y, CELL + 3, SNAKE_HEAD)
        for _, s in ipairs({ -1, 1 }) do
            local ex = hpt.x + dx * 8 - dy * s * 8
            local ey = hpt.y + dy * 8 + dx * s * 8
            dot(ex, ey, 10, WHITE)
            dot(ex + dx * 2, ey + dy * 2, 4.5, INK)
        end
    end
    -- Light mode: dark overlay with a stepped circular spotlight on the head.
    if has_feature("light") and pics.example_px ~= nil then
        local R = CELL * 3.4
        local bands = ROWS * 2
        for b = 0, bands - 1 do
            local byy = BOARD_Y + paint_oy + b * CELL / 2
            local ddy = (byy + CELL / 4) - hpt.y
            local chord = math.sqrt(math.max(R * R - ddy * ddy, 0))
            local ar = math.abs(ddy) / R
            local alpha = 246
            if ar < 0.3 then alpha = 36 elseif ar < 0.55 then alpha = 95 elseif ar < 0.78 then alpha = 165 elseif ar < 0.95 then alpha = 215 end
            local lx, rx = hpt.x - chord, hpt.x + chord
            local bx0 = BOARD_X + paint_ox
            local bx1 = bx0 + BOARD_W
            if lx > bx0 then sprite(pics.example_px, bx0, byy, lx - bx0, CELL / 2, { 4, 4, 6, alpha }, 0.25, 0.25, 0.75, 0.75) end
            if rx < bx1 then sprite(pics.example_px, rx, byy, bx1 - rx, CELL / 2, { 4, 4, 6, alpha }, 0.25, 0.25, 0.75, 0.75) end
        end
    end
end

local function paint()
    paint_ox, paint_oy = 0, 0
    if shake_left > 0 then
        local m = shake_mag * math.clamp(shake_left / shake_dur, 0, 1)
        paint_ox = (math.random() * 2 - 1) * m
        paint_oy = (math.random() * 2 - 1) * m
    end
    try_section("bg", draw_background)
    try_section("board", draw_board)
    try_section("ui", draw_status) -- before snake/FX: never starved by the sprite budget
    try_section("food", draw_food)
    try_section("snake", draw_snake)
    try_section("fx", draw_fx)
end

local function paint_frame()
    ensure_pics()
    if pics.example_px == nil or pics.example_glyphs == nil then return end
    if not rt_attach() then return end
    ncall("HUD::SET_TEXT_RENDER_ID", "i32->", rt.id)
    local ok, err = pcall(paint)
    ncall("HUD::SET_TEXT_RENDER_ID", "i32->", 0)
    if not ok then
        log("paint: " .. tostring(err))
        return
    end
    rt.drawn += 1
    -- Link (and re-link only when the stock screen has displaced us):
    -- the stock screen asserts its own target when it opens, possibly
    -- after our first link, so check every frame and put ours back.
    local okc, cur = ncall("HUD::_GET_ENTITY_RENDER_TARGET_ID", "h,i32->i32", rt.entity, 0)
    if okc and type(cur) == "number" and cur ~= rt.id then
        ncall("GRAPHICS::_UPDATE_RENDER_TARGET_ON_ENTITY", "h,i32,i32->i32", rt.entity, 0, rt.id) -- vise-validate: ignore
        if not rt.linked then
            log("handset linked to " .. APP_LABEL .. " RT " .. tostring(rt.id) .. " (was showing " .. tostring(cur) .. ")")
        elseif not relink_noted then
            relink_noted = true
            log("stock displaced our RT (now " .. tostring(cur) .. "), re-linked")
        end
        rt.linked = true
    elseif okc then
        rt.linked = true
    end
end

-- ---------------- phone event detection (UIEVENTS peek) ----------------

local NAV_CONTROLS = {}
for _, name in ipairs({
    "INPUT_FRONTEND_NAV_UP", "INPUT_FRONTEND_NAV_DOWN", "INPUT_FRONTEND_NAV_LEFT", "INPUT_FRONTEND_NAV_RIGHT",
    "INPUT_FRONTEND_UP", "INPUT_FRONTEND_DOWN", "INPUT_FRONTEND_LEFT", "INPUT_FRONTEND_RIGHT",
    "INPUT_GAME_MENU_UP", "INPUT_GAME_MENU_DOWN", "INPUT_GAME_MENU_LEFT", "INPUT_GAME_MENU_RIGHT",
    "INPUT_CELLPHONE_UP", "INPUT_CELLPHONE_DOWN", "INPUT_CELLPHONE_LEFT", "INPUT_CELLPHONE_RIGHT",
    "INPUT_CELLPHONE_SCROLL_FORWARD", "INPUT_CELLPHONE_SCROLL_BACKWARD",
}) do
    table.insert(NAV_CONTROLS, vise.joaat(name))
end

local function hold_navigation()
    for _, control in ipairs(NAV_CONTROLS) do
        pcall(vise.native.call, "PAD::DISABLE_CONTROL_ACTION", "i32,u32,b->", 0, control, true)
    end
end

local function leave_ours(why)
    if not in_ours then return end
    in_ours = false
    home_cleared_seen = nil
    if game_state == "playing" or game_state == "paused" then game_state = "ready" end -- pause the run
    rt_detach()
    log("screen left (" .. why .. ")")
end

local function enter_ours(how)
    in_ours = true
    relink_noted = false
    -- Resume the run in progress (fresh runs reset at load/retry; game-over stays).
    apply_name_override()
    log("opened via " .. how)
end

-- All launches reported for our handle right now (drained).
local function launches()
    local ph = phone_table()
    if ph == nil or phone_app_id == nil or type(ph.app_poll) ~= "function" then return 0 end
    local n = 0
    for _ = 1, 8 do
        local ok, got = pcall(ph.app_poll, phone_app_id)
        local hit = ok and ((type(got) == "number" and got ~= 0) or got == true)
        if not hit then break end
        n += 1
    end
    return n
end

local function focus_tick()
    local ph = phone_table()
    if ph == nil or phone_app_id == nil or type(ph.screen_state) ~= "function" then return end
    local ok, s = pcall(ph.screen_state)
    if not ok or type(s) ~= "table" then return end
    local cleared = if type(s.home_clear_generation) == "number" then s.home_clear_generation else nil
    if in_ours then
        if home_cleared_seen == nil then
            home_cleared_seen = cleared
        elseif cleared ~= nil and cleared ~= home_cleared_seen then
            leave_ours("home returned without a message")
            return
        end
    end
    if (s.focused_app_kind == "vise_app" and s.focused_app_id == phone_app_id)
        or (saved_clone ~= nil and s.focused_app_id == saved_clone) then
        focus_ours_at = now()
    elseif s.focused_app_kind ~= "none" then
        focus_ours_at = nil
    end
end

local function phone_tick()
    local okp, pending = ncall("UIEVENTS::EVENTS_UI_IS_PENDING", "u32->b", CHANNEL)
    if not okp or not pending then return end
    -- Launches counted at earlier peeks are stale for this open.
    launches()
    local msg = buffer.create(128)
    local ok, got = ncall("UIEVENTS::EVENTS_UI_PEEK_MESSAGE", "u32,buf->b", CHANNEL, msg)
    if not ok or not got then return end
    local kind = buffer.readu32(msg, 0)
    local arg = buffer.readu32(msg, 8)

    if kind == MSG_FOCUS then
        if arg ~= 0 then
            grid_focus_tile = arg
            if in_ours then leave_ours("tile focus") end
        end
    elseif kind == MSG_ACTION and arg == ACTION_OPEN and not in_ours then
        local ours_recently = focus_ours_at ~= nil and (now() - focus_ours_at) <= math.max(FOCUS_KEPT, 2.0)
        local grid_ours = grid_focus_tile == phone_app_id
            or (saved_clone ~= nil and grid_focus_tile == saved_clone)
        if launches() > 0 or ours_recently or grid_ours then
            enter_ours("event open")
            home_cleared_seen = nil
        else
            log("open peek not counted ours: grid_focus=" .. tostring(grid_focus_tile)
                .. " ours=" .. tostring(phone_app_id) .. " stock=" .. tostring(saved_clone))
        end
    elseif kind == MSG_ACTION and arg == ACTION_CLOSE then
        leave_ours("closed")
    elseif in_ours and kind == MSG_ACTION and arg == ACTION_BACK then
        leave_ours("back")
    elseif in_ours and kind == MSG_ACTION then
        -- A press meant for the stock screen underneath: take it off the
        -- queue so it never acts. Our own input is read separately.
        ncall("UIEVENTS::EVENTS_UI_POP_MESSAGE", "u32->", CHANNEL)
    end
end

-- ---------------- input ----------------

local function pressed(name)
    local ok, down = pcall(vise.input.just_pressed, name)
    return ok and down == true
end

local function pad_pressed(name)
    local ok, down = pcall(vise.input.pad_just_pressed, name)
    return ok and down == true
end

local function wrap_idx(v, delta, maxv)
    v += delta
    if v < 1 then v = maxv elseif v > maxv then v = 1 end
    return v
end

local function adjust_menu(delta)
    menu_dirty = true
    if menu_sel == 1 then
        mode_opt_idx = wrap_idx(mode_opt_idx, delta, #MODE_OPTIONS)
        apply_mode_option()
        reset_game()
        game_state = "menu"
    elseif menu_sel == 2 then
        apples_idx = wrap_idx(apples_idx, delta, 3)
        apples = {}
        ensure_apples()
    elseif menu_sel == 3 then
        speed_idx = wrap_idx(speed_idx, delta, 3)
    elseif menu_sel == 4 then
        map_idx = wrap_idx(map_idx, delta, 3)
        apply_map_size(true)
    end
end

local function start_from_menu()
    reset_game()
    game_state = "playing"
    menu_return = "none"
    menu_dirty = false
    play_sound("media/sounds/snake_start.wav")
    log("start mode=" .. mode_display() .. " apples=" .. tostring(APPLES_VALUES[apples_idx])
        .. " speed=" .. SPEED_NAMES[speed_idx] .. " map=" .. tostring(MAP_SIZES[map_idx]))
end

local function activate_pause()
    if pause_sel == 1 then
        game_state = "playing"
    elseif pause_sel == 2 then
        reset_game()
        game_state = "playing"
        play_sound("media/sounds/snake_start.wav")
    elseif pause_sel == 3 then
        menu_return = "paused"
        menu_dirty = false
        game_state = "menu"
    elseif pause_sel == 4 then
        leave_ours("quit")
    end
end

local function handle_input(dt)
    nav_cooldown = math.max(0, nav_cooldown - (dt or 0))
    if game_state == "paused" then
        if nav_cooldown <= 0 and (pressed("UP") or pressed("W") or pad_pressed("DPAD_UP")) then
            nav_cooldown = 0.12
            pause_sel = wrap_idx(pause_sel, -1, 4)
        elseif nav_cooldown <= 0 and (pressed("DOWN") or pressed("S") or pad_pressed("DPAD_DOWN")) then
            nav_cooldown = 0.12
            pause_sel = wrap_idx(pause_sel, 1, 4)
        elseif pressed("TAB") or (pad_pressed("SQUARE") or pad_pressed("X")) then
            menu_return = "paused"
            menu_dirty = false
            game_state = "menu"
        elseif pressed("SPACE") or pad_pressed("TRIANGLE") or pad_pressed("Y") then
            game_state = "playing"
        elseif pressed("ENTER") or pressed("RETURN") or pad_pressed("A") or pad_pressed("CROSS") then
            activate_pause()
        elseif pressed("BACKSPACE") or pad_pressed("B") or pad_pressed("CIRCLE") then
            game_state = "playing"
        end
        return
    end
    if game_state == "menu" then
        if nav_cooldown <= 0 and (pressed("UP") or pressed("W") or pad_pressed("DPAD_UP")) then
            nav_cooldown = 0.12
            menu_sel = wrap_idx(menu_sel, -1, 4)
        elseif nav_cooldown <= 0 and (pressed("DOWN") or pressed("S") or pad_pressed("DPAD_DOWN")) then
            nav_cooldown = 0.12
            menu_sel = wrap_idx(menu_sel, 1, 4)
        elseif nav_cooldown <= 0 and (pressed("LEFT") or pressed("A") or pad_pressed("DPAD_LEFT")) then
            nav_cooldown = 0.12
            adjust_menu(-1)
        elseif nav_cooldown <= 0 and (pressed("RIGHT") or pressed("D") or pad_pressed("DPAD_RIGHT")) then
            nav_cooldown = 0.12
            adjust_menu(1)
        elseif pressed("ENTER") or pressed("RETURN") or pressed("SPACE") or pad_pressed("A") or pad_pressed("CROSS") then
            start_from_menu()
        elseif pressed("BACKSPACE") or pad_pressed("B") or pad_pressed("CIRCLE") then
            if menu_return == "paused" and not menu_dirty then
                game_state = "paused"
            elseif menu_return == "ready" and not menu_dirty then
                game_state = "ready"
            else
                leave_ours("back key")
            end
        end
        return
    end
    if game_state == "over" and (pressed("BACKSPACE") or pressed("TAB") or pad_pressed("B") or pad_pressed("CIRCLE") or (pad_pressed("SQUARE") or pad_pressed("X"))) then
        reset_game()
        menu_return = "over"
        menu_dirty = false
        game_state = "menu"
        return
    end
    if game_state == "playing" and (pressed("TAB") or (pad_pressed("SQUARE") or pad_pressed("X"))) then
        menu_return = "paused"
        menu_dirty = false
        game_state = "menu"
        return
    end
    if game_state == "ready" and (pressed("TAB") or (pad_pressed("SQUARE") or pad_pressed("X"))) then
        menu_return = "ready"
        menu_dirty = false
        game_state = "menu"
        return
    end
    if game_state == "playing" and (pressed("SPACE") or pad_pressed("TRIANGLE") or pad_pressed("Y")) then
        game_state = "paused"
        pause_sel = 1
        return
    end
    if pressed("UP") or pressed("W") or pad_pressed("DPAD_UP") then
        set_direction(0, -1)
    elseif pressed("DOWN") or pressed("S") or pad_pressed("DPAD_DOWN") then
        set_direction(0, 1)
    elseif pressed("LEFT") or pressed("A") or pad_pressed("DPAD_LEFT") then
        set_direction(-1, 0)
    elseif pressed("RIGHT") or pressed("D") or pad_pressed("DPAD_RIGHT") then
        set_direction(1, 0)
    elseif pressed("ENTER") or pressed("RETURN") or pressed("SPACE") or pad_pressed("A") or pad_pressed("CROSS") then
        if game_state == "over" then
            reset_game()
            game_state = "playing"
            play_sound("media/sounds/snake_start.wav")
        elseif game_state == "ready" then
            game_state = "playing"
            play_sound("media/sounds/snake_start.wav")
        end
    elseif pressed("BACKSPACE") or pad_pressed("B") or pad_pressed("CIRCLE") then
        leave_ours("back key")
    end
end

local function unregister_tile()
    local ph = phone_table()
    if phone_app_id ~= nil and ph ~= nil then
        ph.app_remove(phone_app_id)
    end
    phone_app_id = nil
end

log("loaded (in-handset RT screen, event-detected)")

vise.on_tick(function(dt)
    ClonePool.pump(dt)

    if phone_app_id == nil then
        retry_left -= dt
        if retry_left <= 0 then
            retry_left = 2.0
            if type(vise.gameui) == "table" and vise.gameui.available() then
                if icon_key == nil then
                    local key = vise.gameui.picture_load(ICON_PATH)
                    if type(key) == "string" then icon_key = key end
                end
                if icon_key ~= nil then
                    ensure_pics()
                    ClonePool.request({
                        key = APP_ID, name = APP_ID, label = APP_LABEL,
                        icon_key = icon_key, avoid_names = avoided_screens(),
                        on_done = function(ok, id, stock, err)
                            if ok then
                                phone_app_id = id
                                if type(stock) == "number" then
                                    saved_clone = stock
                                end
                                apply_name_override()
                                log("tile " .. tostring(id) .. " cloning stock " .. tostring(stock))
                            else
                                retry_left = 2.0
                                log("tile request failed: " .. tostring(err))
                            end
                        end,
                    })
                end
            elseif not said_offline then
                said_offline = true
                log("gameui unavailable: " .. tostring(type(vise.gameui) == "table" and vise.gameui.status() or "no table"))
            end
        end
    end

    focus_tick()
    phone_tick()


    if in_ours then
        hold_navigation()
        handle_input(dt)
        if in_ours then
            snake_update(dt)
            update_snake_anim(dt)
            update_fx(dt)
            paint_frame()
        end
    end
end)

vise.on_unload(function()
    rt_detach()
    if overridden_label_hash ~= nil and type(vise.gameui) == "table" then
        pcall(vise.gameui.text_clear, overridden_label_hash)
    end
    unregister_tile()
end)
