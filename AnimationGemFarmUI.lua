-- language: Lua 5.1 (Roblox) | runtime: Delta (Android) | Compact UI + Auto-Rejoin + Save Config + Anti-AFK

local players      = game:GetService("Players")
local run_service  = game:GetService("RunService")
local core_gui     = game:GetService("CoreGui")
local uis          = game:GetService("UserInputService")
local rep_storage  = game:GetService("ReplicatedStorage")
local http_service = game:GetService("HttpService")
local tp_service   = game:GetService("TeleportService")
local vu           = game:GetService("VirtualUser")

local local_player = players.LocalPlayer
if not game:IsLoaded() then game.Loaded:Wait() end

local ALLOWED_PLACE_ID = 92988179331597
if game.PlaceId ~= ALLOWED_PLACE_ID then
    return
end

task.spawn(function()
    pcall(function()
        loadstring(game:HttpGet("https://raw.githubusercontent.com/Bac0nHck/Scripts/refs/heads/main/BundleAnimations.lua"))()
    end)
end)
local SAVE_FILE = "gem_farm_config.json"

-- === Config & State ===
local Config = {
    target_gems = 1000000,
    jump_delay  = 4,
    max_rebirth = 6,
}

local State = {
    sweep     = false,
    rebirth   = false,
    playtime  = false,
    afk_zone  = false,
    anti_afk  = false,
}

local Threads = {}
local Connections = {}
local StatusLabel = nil
local ToggleUpdaters = {}
local InputUpdaters = {}
local rejoining = false

-- === Save / Load Helpers ===
local function can_use_fs()
    return type(isfile) == "function" and type(readfile) == "function" and type(writefile) == "function"
end

local function save_settings()
    if not can_use_fs() then return end
    local payload = {
        Config = Config,
        State  = State,
    }
    pcall(function()
        writefile(SAVE_FILE, http_service:JSONEncode(payload))
    end)
end

local function load_settings()
    if not can_use_fs() then return end
    local ok, exists = pcall(isfile, SAVE_FILE)
    if not ok or not exists then return end

    local read_ok, raw = pcall(readfile, SAVE_FILE)
    if not read_ok or type(raw) ~= "string" then return end

    local dec_ok, data = pcall(function()
        return http_service:JSONDecode(raw)
    end)
    if not dec_ok or type(data) ~= "table" then return end

    if type(data.Config) == "table" then
        if tonumber(data.Config.target_gems) then Config.target_gems = tonumber(data.Config.target_gems) end
        if tonumber(data.Config.jump_delay)  then Config.jump_delay  = math.max(0.1, tonumber(data.Config.jump_delay)) end
        if tonumber(data.Config.max_rebirth) then Config.max_rebirth = math.floor(tonumber(data.Config.max_rebirth)) end
    end

    if type(data.State) == "table" then
        for k in pairs(State) do
            if type(data.State[k]) == "boolean" then
                State[k] = data.State[k]
            end
        end
    end
end

load_settings()

local function log_status(msg)
    print(msg)
    if StatusLabel then
        StatusLabel.Text = tostring(msg)
    end
end

local function do_rejoin()
    if rejoining then return end
    rejoining = true
    log_status("[rejoin] tier 7 claimed, rejoining...")
    task.wait(1)
    pcall(function()
        tp_service:TeleportToPlaceInstance(game.PlaceId, game.JobId, local_player)
    end)
    task.wait(4)
    pcall(function()
        tp_service:Teleport(game.PlaceId, local_player)
    end)
end

-- === Core Helper Functions ===
local function get_char()
    local char = local_player.Character or local_player.CharacterAdded:Wait()
    char:WaitForChild("HumanoidRootPart")
    return char
end

local function get_leaderstat(name)
    local stats = local_player:FindFirstChild("leaderstats")
    return stats and stats:FindFirstChild(name)
end

local function get_hrp()
    return get_char().HumanoidRootPart
end

local function teleport_character(target_cframe)
    local char = get_char()
    local hrp = char.HumanoidRootPart
    hrp.AssemblyLinearVelocity = Vector3.zero
    hrp.AssemblyAngularVelocity = Vector3.zero
    char:PivotTo(target_cframe)
end

local function get_checkpoint_part(cp)
    if cp:IsA("BasePart") then return cp end
    return cp:FindFirstChild("SpawnPad") or cp:FindFirstChild("SpawnCheckpoint")
        or cp:FindFirstChildWhichIsA("BasePart")
end

local function fire_touch(part)
    if not part then return false end
    local hrp = get_hrp()
    local ok = pcall(function()
        firetouchinterest(hrp, part, 0)
        task.wait()
        firetouchinterest(hrp, part, 1)
    end)
    if not ok then warn("[touch] firetouchinterest failed on " .. part:GetFullName()) end
    return ok
end

-- === Obelisk & Portal Scanners ===
local function is_under_checkpoints(inst)
    local anc = inst.Parent
    while anc do
        if anc.Name == "Checkpoints" then return true end
        anc = anc.Parent
    end
    return false
end

local function get_obelisk_part(container)
    local obelisk = container:FindFirstChild("Obelisk")
    if not obelisk then return nil end
    if obelisk:IsA("BasePart") then return obelisk end
    return obelisk:FindFirstChildWhichIsA("BasePart") or obelisk
end

local function scan_obelisk_candidates()
    local candidates = {}
    for _, inst in workspace:GetDescendants() do
        if (inst:IsA("Model") or inst:IsA("Folder")) and inst:FindFirstChild("Obelisk") then
            local part = get_obelisk_part(inst)
            if part then
                local pos = part:IsA("BasePart") and part.Position or part:GetPivot().Position
                table.insert(candidates, {part = part, pos = pos})
            end
        elseif inst.Name == "TouchInterest" and inst:IsA("BasePart") and not is_under_checkpoints(inst) then
            table.insert(candidates, {part = inst, pos = inst.Position})
        end
    end
    return candidates
end

local function find_nearest_obelisk()
    local origin = get_hrp().Position
    local candidates = scan_obelisk_candidates()
    if #candidates == 0 then return nil end

    for radius = 50, 3000, 50 do
        local best, best_dist
        for _, c in candidates do
            local d = (c.pos - origin).Magnitude
            if d <= radius and (not best_dist or d < best_dist) then
                best, best_dist = c, d
            end
        end
        if best then return best.part end
        task.wait()
    end

    local best, best_dist
    for _, c in candidates do
        local d = (c.pos - origin).Magnitude
        if not best_dist or d < best_dist then best, best_dist = c, d end
    end
    return best and best.part
end

local function find_nearest_portal_part()
    local origin = get_hrp().Position
    local best_part, best_dist = nil, math.huge

    for _, container in workspace:GetChildren() do
        if container:IsA("Model") then
            for _, child in container:GetDescendants() do
                if child.Name:match("^Teleport%d+$") then
                    local dist = (container:GetPivot().Position - origin).Magnitude
                    if dist < best_dist then
                        local part = get_checkpoint_part(child)
                        if part then
                            best_dist = dist
                            best_part = part
                        end
                    end
                    break
                end
            end
        end
    end
    return best_part
end

local function stream_in_checkpoint(stage_num, checkpoints_folder, timeout)
    local portal_part = find_nearest_portal_part()
    if portal_part then
        teleport_character(portal_part.CFrame + Vector3.new(0, 3, 0))
        log_status("[stream] tp'd to portal for " .. stage_num)
    else
        local root_portal = workspace:FindFirstChild("Portal")
        if root_portal then
            local part = get_checkpoint_part(root_portal)
            if part then
                fire_touch(part)
                log_status("[stream] touched Portal for " .. stage_num)
            else
                return nil
            end
        else
            return nil
        end
    end

    local start = os.clock()
    while os.clock() - start < timeout do
        local cp = checkpoints_folder:FindFirstChild(tostring(stage_num))
        local part = cp and get_checkpoint_part(cp)
        if part then return part end
        task.wait(1)
    end
    return nil
end

local function reset_character()
    local char = get_char()
    local humanoid = char:FindFirstChildOfClass("Humanoid")
    if not humanoid then return false end

    local new_char_ready = false
    local conn
    conn = local_player.CharacterAdded:Connect(function(new_char)
        new_char:WaitForChild("HumanoidRootPart")
        new_char:WaitForChild("Humanoid")
        new_char_ready = true
    end)

    humanoid.Health = 0
    local start = os.clock()
    while not new_char_ready and os.clock() - start < 15 do
        task.wait(0.25)
    end
    conn:Disconnect()
    return new_char_ready
end

-- === Feature Routines ===
local function stop_anti_afk()
    if Connections.anti_afk then
        Connections.anti_afk:Disconnect()
        Connections.anti_afk = nil
    end
end

local function start_anti_afk()
    stop_anti_afk()
    Connections.anti_afk = local_player.Idled:Connect(function()
        if not State.anti_afk then return end
        pcall(function()
            vu:CaptureController()
            vu:ClickButton2(Vector2.new())
        end)
        log_status("[anti-afk] prevented idle kick")
    end)
    log_status("[anti-afk] active")
    while State.anti_afk do
        task.wait(1)
    end
end

local function sweep_checkpoints(is_rebirth_call)
    local checkpoints_folder = workspace:FindFirstChild("Checkpoints")
    local stage_stat = get_leaderstat("Stage")
    if not checkpoints_folder or not stage_stat then
        log_status("[sweep] Missing Checkpoints or Stage")
        return
    end

    local stage_num = math.max(1, stage_stat.Value)

    while stage_num < 100 and (State.sweep or (is_rebirth_call and State.rebirth)) do
        local before = stage_stat.Value
        local stall_count = 0
        local try_stage = stage_num

        while stage_stat.Value <= before and stall_count < 3 and (State.sweep or (is_rebirth_call and State.rebirth)) do
            local cp = checkpoints_folder:FindFirstChild(tostring(try_stage))
            local part = cp and get_checkpoint_part(cp)
            if not part then
                log_status("[sweep] stream stage " .. try_stage)
                part = stream_in_checkpoint(try_stage, checkpoints_folder, 15)
            end
            if part then
                log_status("[sweep] tp -> stage " .. try_stage)
                teleport_character(part.CFrame + Vector3.new(0, 3, 0))
            end
            run_service.Heartbeat:Wait()
            task.wait(Config.jump_delay)

            if stage_stat.Value > before then break end
            stall_count += 1
            if stall_count == 1 then try_stage = stage_num + 1 end
        end

        if stage_stat.Value > before then
            stage_num = stage_stat.Value
        else
            local obelisk = find_nearest_obelisk()
            local obelisk_advanced = false
            if obelisk then
                log_status("[sweep] obelisk @ stage " .. stage_num)
                fire_touch(obelisk)
                task.wait(Config.jump_delay)
                obelisk_advanced = stage_stat.Value > before
            end

            if obelisk_advanced then
                stage_num = stage_stat.Value
            else
                log_status("[sweep] resetting...")
                if reset_character() and stage_stat.Value > before then
                    stage_num = stage_stat.Value
                else
                    log_status("[sweep] stopped @ " .. stage_num)
                    break
                end
            end
        end
    end
end

local function sweep_portals()
    local portal_folder = workspace:FindFirstChild("Portal")
    if not portal_folder then return end

    for _, portal in portal_folder:GetDescendants() do
        if not State.sweep then break end
        if portal.Name:match("^Teleport%d+$") then
            local part = get_checkpoint_part(portal)
            if part then
                fire_touch(part)
                log_status("[portals] " .. portal.Name)
                task.wait(Config.jump_delay)
            end
        end
    end
end

local function sweep_all()
    sweep_checkpoints(false)
    if State.sweep then
        sweep_portals()
    end
    log_status("[sweep] done")
end

local function rebirth_once()
    local rebirth_event = rep_storage:FindFirstChild("RebirthEvent")
    if not rebirth_event then return false end

    local rebirth_stat = get_leaderstat("Rebirth")
    local before = rebirth_stat and rebirth_stat.Value or 0
    local result = nil

    local conn = rebirth_event.OnClientEvent:Connect(function(payload)
        if type(payload) == "table" then
            if payload.type == "RebirthSuccess" then result = true
            elseif payload.type == "RebirthFailed" then result = false end
        end
    end)

    for _ = 1, 10 do
        if not State.rebirth then break end
        pcall(function() rebirth_event:FireServer("Rebirth") end)
        task.wait(Config.jump_delay)
        if result ~= nil then break end
        if rebirth_stat and rebirth_stat.Value > before then result = true; break end
    end

    conn:Disconnect()
    return result == true
end

local function rebirth_until_max()
    while State.rebirth do
        local rebirth_stat = get_leaderstat("Rebirth")
        local current = rebirth_stat and rebirth_stat.Value or 0
        if current >= Config.max_rebirth then
            log_status("[rebirth] maxed @ " .. current)
            break
        end

        local stage_stat = get_leaderstat("Stage")
        if stage_stat and stage_stat.Value < 100 then
            sweep_checkpoints(true)
        end

        if not State.rebirth then break end
        log_status("[rebirth] firing...")
        if not rebirth_once() then
            log_status("[rebirth] stopped @ " .. current)
            break
        end
    end
end

local function farm_playtime_rewards()
    local playtime_event = rep_storage:FindFirstChild("PlaytimeEvent")
    if not playtime_event then
        log_status("[playtime] event missing")
        return
    end

    local thresholds = {300, 600, 900, 1200, 1500, 1800, 2400, 3000, 3600, 4200, 5400, 9000}
    local stop_at_tier = 7
    local elapsed = 0
    local claimed = {}

    local conn = playtime_event.OnClientEvent:Connect(function(action, value)
        if action == "Update" then elapsed = value
        elseif action == "Claimed" then
            claimed[value] = true
            if value == stop_at_tier then
                log_status("[playtime] tier 7 (12K) claimed!")
            end
        end
    end)
    Connections.playtime = conn

    log_status("[playtime] active (1-7)")
    while State.playtime do
        if claimed[stop_at_tier] then
            conn:Disconnect()
            do_rejoin()
            return
        end
        for tier = 1, stop_at_tier do
            if not claimed[tier] and elapsed >= thresholds[tier] then
                pcall(function() playtime_event:FireServer("Claim", tier) end)
                log_status("[playtime] claimed T" .. tier)
                if tier == stop_at_tier then
                    claimed[stop_at_tier] = true
                    conn:Disconnect()
                    do_rejoin()
                    return
                end
                task.wait(Config.jump_delay)
            end
        end
        task.wait(2)
    end
    conn:Disconnect()
end

local function park_in_afk_zone()
    log_status("[afk] waiting for char...")
    local char = get_char()
    local hrp = char:WaitForChild("HumanoidRootPart")

    log_status("[afk] scanning...")
    local start = os.clock()
    local zone_part = nil
    while os.clock() - start < 30 and State.afk_zone do
        local zone = workspace:FindFirstChild("AFKZONE")
        if zone then
            zone_part = zone:IsA("BasePart") and zone or (zone:FindFirstChild("Touch") or zone:FindFirstChildWhichIsA("BasePart"))
            if zone_part then break end
        end
        task.wait(1)
    end

    if not State.afk_zone then return end

    if not zone_part then
        log_status("[afk] no AFKZONE (TP near first)")
        State.afk_zone = false
        save_settings()
        if ToggleUpdaters.afk_zone then ToggleUpdaters.afk_zone() end
        return
    end

    local pin_cframe = zone_part.CFrame
    hrp.CFrame = pin_cframe
    log_status("[afk] pinned")

    if Connections.afk_hb then Connections.afk_hb:Disconnect() end
    if Connections.afk_respawn then Connections.afk_respawn:Disconnect() end

    Connections.afk_hb = run_service.Heartbeat:Connect(function()
        if not State.afk_zone then return end
        local gems_val = get_leaderstat("Gems")
        if gems_val and gems_val.Value >= Config.target_gems then
            State.afk_zone = false
            save_settings()
            if ToggleUpdaters.afk_zone then ToggleUpdaters.afk_zone() end
            stop_anti_afk()
            if Connections.afk_hb then Connections.afk_hb:Disconnect() end
            if Connections.afk_respawn then Connections.afk_respawn:Disconnect() end
            log_status("[afk] target reached")
            return
        end
        if hrp and hrp.Parent then
            hrp.CFrame = pin_cframe
        else
            char = local_player.Character
            hrp = char and char:FindFirstChild("HumanoidRootPart")
        end
    end)

    Connections.afk_respawn = local_player.CharacterAdded:Connect(function(new_char)
        if not State.afk_zone then return end
        char = new_char
        hrp = new_char:WaitForChild("HumanoidRootPart")
        task.wait(0.2)
        if State.afk_zone and hrp and hrp.Parent then
            hrp.CFrame = pin_cframe
        end
    end)

    while State.afk_zone do
        task.wait(1)
    end
end

-- === Compact UI Construction ===
local FULL_H = 298
local MINI_H = 30
local WIN_W  = 292

local parent_gui = (gethui and gethui()) or core_gui:FindFirstChild("RobloxGui") or local_player:WaitForChild("PlayerGui")
local old_gui = parent_gui:FindFirstChild("GemFarmUI")
if old_gui then old_gui:Destroy() end

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "GemFarmUI"
ScreenGui.ResetOnSpawn = false
ScreenGui.Parent = parent_gui

local MainFrame = Instance.new("Frame")
MainFrame.Name = "MainFrame"
MainFrame.Size = UDim2.new(0, WIN_W, 0, FULL_H)
MainFrame.Position = UDim2.new(1, -WIN_W - 12, 0.5, -math.floor(FULL_H / 2))
MainFrame.BackgroundColor3 = Color3.fromRGB(20, 22, 28)
MainFrame.BorderSizePixel = 0
MainFrame.Parent = ScreenGui
Instance.new("UICorner", MainFrame).CornerRadius = UDim.new(0, 8)

local MainStroke = Instance.new("UIStroke")
MainStroke.Color = Color3.fromRGB(52, 58, 74)
MainStroke.Thickness = 1.2
MainStroke.Parent = MainFrame

-- Title Bar
local TopBar = Instance.new("Frame")
TopBar.Size = UDim2.new(1, 0, 0, MINI_H)
TopBar.BackgroundColor3 = Color3.fromRGB(28, 31, 40)
TopBar.BorderSizePixel = 0
TopBar.Parent = MainFrame
Instance.new("UICorner", TopBar).CornerRadius = UDim.new(0, 8)

local Title = Instance.new("TextLabel")
Title.Size = UDim2.new(1, -64, 1, 0)
Title.Position = UDim2.new(0, 10, 0, 0)
Title.BackgroundTransparency = 1
Title.Text = "Gem & Obby Farm"
Title.TextColor3 = Color3.fromRGB(238, 242, 252)
Title.Font = Enum.Font.GothamBold
Title.TextSize = 13
Title.TextXAlignment = Enum.TextXAlignment.Left
Title.Parent = TopBar

local MinBtn = Instance.new("TextButton")
MinBtn.Size = UDim2.new(0, 24, 0, 20)
MinBtn.Position = UDim2.new(1, -54, 0.5, -10)
MinBtn.BackgroundColor3 = Color3.fromRGB(46, 51, 65)
MinBtn.Text = "-"
MinBtn.TextColor3 = Color3.new(1, 1, 1)
MinBtn.Font = Enum.Font.GothamBold
MinBtn.TextSize = 14
MinBtn.Parent = TopBar
Instance.new("UICorner", MinBtn).CornerRadius = UDim.new(0, 5)

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.new(0, 24, 0, 20)
CloseBtn.Position = UDim2.new(1, -26, 0.5, -10)
CloseBtn.BackgroundColor3 = Color3.fromRGB(185, 55, 65)
CloseBtn.Text = "X"
CloseBtn.TextColor3 = Color3.new(1, 1, 1)
CloseBtn.Font = Enum.Font.GothamBold
CloseBtn.TextSize = 11
CloseBtn.Parent = TopBar
Instance.new("UICorner", CloseBtn).CornerRadius = UDim.new(0, 5)

-- Dragging (Touch + Mouse)
local dragging, drag_start, start_pos
TopBar.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        drag_start = input.Position
        start_pos = MainFrame.Position
    end
end)
uis.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - drag_start
        MainFrame.Position = UDim2.new(start_pos.X.Scale, start_pos.X.Offset + delta.X, start_pos.Y.Scale, start_pos.Y.Offset + delta.Y)
    end
end)
uis.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = false
    end
end)

-- Body
local Body = Instance.new("Frame")
Body.Size = UDim2.new(1, -14, 1, -36)
Body.Position = UDim2.new(0, 7, 0, 33)
Body.BackgroundTransparency = 1
Body.Parent = MainFrame

-- 1. Live Stats at Top
local StatsBar = Instance.new("TextLabel")
StatsBar.Size = UDim2.new(1, 0, 0, 22)
StatsBar.BackgroundColor3 = Color3.fromRGB(15, 17, 22)
StatsBar.Text = "Stage: -- | Rebirth: -- | Gems: --"
StatsBar.TextColor3 = Color3.fromRGB(115, 220, 175)
StatsBar.Font = Enum.Font.GothamSemibold
StatsBar.TextSize = 11
StatsBar.Parent = Body
Instance.new("UICorner", StatsBar).CornerRadius = UDim.new(0, 5)

-- 2. Config Targets Right Under Stats
local ConfigRow = Instance.new("Frame")
ConfigRow.Size = UDim2.new(1, 0, 0, 38)
ConfigRow.Position = UDim2.new(0, 0, 0, 26)
ConfigRow.BackgroundColor3 = Color3.fromRGB(27, 30, 38)
ConfigRow.Parent = Body
Instance.new("UICorner", ConfigRow).CornerRadius = UDim.new(0, 6)

local function create_input(label_txt, config_key, x_scale, width_scale, sanitize)
    local Holder = Instance.new("Frame")
    Holder.Size = UDim2.new(width_scale, -4, 1, -4)
    Holder.Position = UDim2.new(x_scale, 2, 0, 2)
    Holder.BackgroundTransparency = 1
    Holder.Parent = ConfigRow

    local Lbl = Instance.new("TextLabel")
    Lbl.Size = UDim2.new(1, 0, 0, 13)
    Lbl.BackgroundTransparency = 1
    Lbl.Text = label_txt
    Lbl.TextColor3 = Color3.fromRGB(165, 175, 195)
    Lbl.Font = Enum.Font.Gotham
    Lbl.TextSize = 9
    Lbl.Parent = Holder

    local Box = Instance.new("TextBox")
    Box.Size = UDim2.new(1, 0, 0, 18)
    Box.Position = UDim2.new(0, 0, 0, 14)
    Box.BackgroundColor3 = Color3.fromRGB(16, 18, 24)
    Box.Text = tostring(Config[config_key])
    Box.TextColor3 = Color3.new(1, 1, 1)
    Box.Font = Enum.Font.GothamSemibold
    Box.TextSize = 11
    Box.ClearTextOnFocus = false
    Box.Parent = Holder
    Instance.new("UICorner", Box).CornerRadius = UDim.new(0, 4)

    InputUpdaters[config_key] = function()
        Box.Text = tostring(Config[config_key])
    end

    Box.FocusLost:Connect(function()
        local num = tonumber(Box.Text)
        if num then
            Config[config_key] = sanitize(num)
            Box.Text = tostring(Config[config_key])
            save_settings()
        else
            Box.Text = tostring(Config[config_key])
        end
    end)
end

create_input("Target Gems", "target_gems", 0, 0.44, function(v) return v end)
create_input("Delay (s)", "jump_delay", 0.44, 0.28, function(v) return math.max(0.1, v) end)
create_input("Max Rebirth", "max_rebirth", 0.72, 0.28, function(v) return math.floor(v) end)

-- 3. Compact Toggles
local y_offset = 68

local function create_toggle(label_text, state_key, on_start, on_stop)
    local Row = Instance.new("Frame")
    Row.Size = UDim2.new(1, 0, 0, 28)
    Row.Position = UDim2.new(0, 0, 0, y_offset)
    Row.BackgroundColor3 = Color3.fromRGB(28, 31, 40)
    Row.Parent = Body
    Instance.new("UICorner", Row).CornerRadius = UDim.new(0, 6)

    local Label = Instance.new("TextLabel")
    Label.Size = UDim2.new(1, -64, 1, 0)
    Label.Position = UDim2.new(0, 8, 0, 0)
    Label.BackgroundTransparency = 1
    Label.Text = label_text
    Label.TextColor3 = Color3.fromRGB(225, 230, 240)
    Label.Font = Enum.Font.GothamMedium
    Label.TextSize = 12
    Label.TextXAlignment = Enum.TextXAlignment.Left
    Label.Parent = Row

    local Btn = Instance.new("TextButton")
    Btn.Size = UDim2.new(0, 48, 0, 20)
    Btn.Position = UDim2.new(1, -54, 0.5, -10)
    Btn.BackgroundColor3 = Color3.fromRGB(58, 63, 78)
    Btn.Text = "OFF"
    Btn.TextColor3 = Color3.fromRGB(200, 205, 215)
    Btn.Font = Enum.Font.GothamBold
    Btn.TextSize = 11
    Btn.Parent = Row
    Instance.new("UICorner", Btn).CornerRadius = UDim.new(0, 5)

    local function sync_visual()
        if State[state_key] then
            Btn.BackgroundColor3 = Color3.fromRGB(46, 175, 110)
            Btn.Text = "ON"
            Btn.TextColor3 = Color3.new(1, 1, 1)
        else
            Btn.BackgroundColor3 = Color3.fromRGB(58, 63, 78)
            Btn.Text = "OFF"
            Btn.TextColor3 = Color3.fromRGB(200, 205, 215)
        end
    end
    ToggleUpdaters[state_key] = sync_visual

    local function start_routine()
        if Threads[state_key] then pcall(task.cancel, Threads[state_key]) end
        Threads[state_key] = task.spawn(function()
            on_start()
            if not rejoining then
                State[state_key] = false
                save_settings()
                sync_visual()
            end
        end)
    end

    Btn.MouseButton1Click:Connect(function()
        State[state_key] = not State[state_key]
        save_settings()
        sync_visual()
        if State[state_key] then
            start_routine()
        else
            if Threads[state_key] then pcall(task.cancel, Threads[state_key]) end
            if on_stop then on_stop() end
            log_status(label_text .. " off")
        end
    end)

    sync_visual()
    if State[state_key] then
        start_routine()
    end

    y_offset += 32
end

create_toggle("Sweep Stages & Portals", "sweep", sweep_all)
create_toggle("Auto Rebirth", "rebirth", rebirth_until_max)
create_toggle("Playtime (1-7)", "playtime", farm_playtime_rewards, function()
    if Connections.playtime then Connections.playtime:Disconnect() end
end)
create_toggle("Pin AFK Zone", "afk_zone", park_in_afk_zone, function()
    if Connections.afk_hb then Connections.afk_hb:Disconnect() end
    if Connections.afk_respawn then Connections.afk_respawn:Disconnect() end
end)
create_toggle("Anti AFK", "anti_afk", start_anti_afk, stop_anti_afk)

-- 4. Compact Status Footer
StatusLabel = Instance.new("TextLabel")
StatusLabel.Size = UDim2.new(1, 0, 0, 22)
StatusLabel.Position = UDim2.new(0, 0, 1, -22)
StatusLabel.BackgroundColor3 = Color3.fromRGB(15, 17, 22)
StatusLabel.Text = can_use_fs() and "Loaded config" or "No file API"
StatusLabel.TextColor3 = Color3.fromRGB(180, 190, 210)
StatusLabel.Font = Enum.Font.Gotham
StatusLabel.TextSize = 10
StatusLabel.TextTruncate = Enum.TextTruncate.AtEnd
StatusLabel.Parent = Body
Instance.new("UICorner", StatusLabel).CornerRadius = UDim.new(0, 5)

-- Minimize & Close
local minimized = false
MinBtn.MouseButton1Click:Connect(function()
    minimized = not minimized
    Body.Visible = not minimized
    MainFrame.Size = UDim2.new(0, WIN_W, 0, minimized and MINI_H or FULL_H)
    MinBtn.Text = minimized and "+" or "-"
end)

CloseBtn.MouseButton1Click:Connect(function()
    for k in pairs(State) do State[k] = false end
    for _, t in pairs(Threads) do pcall(task.cancel, t) end
    for _, c in pairs(Connections) do pcall(function() c:Disconnect() end) end
    ScreenGui:Destroy()
end)

-- Live Stats Updater
task.spawn(function()
    while ScreenGui.Parent do
        local stg = get_leaderstat("Stage")
        local reb = get_leaderstat("Rebirth")
        local gem = get_leaderstat("Gems")
        StatsBar.Text = string.format(
            "Stage: %s | Rebirth: %s | Gems: %s",
            stg and tostring(stg.Value) or "?",
            reb and tostring(reb.Value) or "?",
            gem and tostring(gem.Value) or "?"
        )
        task.wait(0.5)
    end
end)
