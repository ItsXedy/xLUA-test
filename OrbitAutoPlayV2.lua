-- Orbit_AutoPlay.lua | Roblox LocalScript via loadstring | mobile, Delta executor | target: Orbit (ReplicatedStorage.Orbit)
-- combined build: autoplay (two exclusive scheduling modes) + safe mode remote patch, one UI.
-- mode SCORE: budget-spend to a target achievement% (great/good/miss spend a loss budget,
--   everything else lands critical_perfect). default 101% = no budget = full crit-perfect run.
-- mode NOTES: exact per-tier counts (miss/good/great/perfect/critical_perfect). anything not
--   accounted for defaults critical_perfect. requested_total > note count trims critical_perfect
--   first. only one mode schedules at a time -- CONFIG.MODE picks which.
-- safe mode: patches the "start" invoke's OUTGOING payload (practice=true) and the INCOMING
--   response (token=0) so the client never sees its real token. server's real response/record
--   is unaffected by the spoof; confirmed this makes the server refuse to save the record.

local run_service = game:GetService("RunService")
local replicated_storage = game:GetService("ReplicatedStorage")
local players = game:GetService("Players")

local orbit_judge = require(replicated_storage.Orbit.OrbitJudge)
local orbit_remote = replicated_storage:WaitForChild("Orbit"):WaitForChild("OrbitRemote")

if _G.stop_orbit_autoplay then
	pcall(_G.stop_orbit_autoplay)
end

----------------------------------------------------------------
-- config -- edit these for future tuning, UI covers the rest
----------------------------------------------------------------
local CONFIG = {
	MODE = "score", -- "score" | "notes", set via UI buttons
	TARGET_ACHIEVEMENT = 101, -- score mode, 0-101
	ALLOW_MISSES = false, -- score mode: let the budget spend into real misses
	PURE_CRIT = true, -- score mode: filler notes (anything not spent on great/good/miss)
	-- land literal critical_perfect only when true. when false, filler uses a wider window that
	-- naturally splits between critical_perfect and perfect (cosmetic only, both coef 1.0, score
	-- identical either way) for a less robotic-looking FAST/LATE spread.
	COUNTS = { miss = 0, good = 0, great = 0, perfect = 0, critical_perfect = 9999 }, -- notes mode
	GOOD_HOLD_RELEASE_FRACTION = 0.2, -- holds scheduled "good" release this far into duration
	LOOKAHEAD_SEC = 0.5,
	HOLD_RELEASE_SLACK = 0.02,
}

----------------------------------------------------------------
-- shared state
----------------------------------------------------------------
local autoplay_enabled = true
local safe_mode_enabled = false
local is_destroyed = false

local live_session = nil
local original_new_session = nil
local original_classify = orbit_judge.classify
local old_namecall

local forced_pointer_active = false
local forced_sector = 0
local forced_aim = nil
local forced_hit_held = false

local active_holds = {}
local fired_ids = {}
local connection = nil
local update_projection = nil -- assigned once the UI builds the projection label; called after
-- every schedule rebuild so it reflects whichever mode/toggle state is currently active

-- note (table identity, never note.id -- chord notes reuse ids) -> scheduled result label:
-- "critical_perfect" | "perfect" | "great" | "good" | "miss"
local score_schedule = {}

----------------------------------------------------------------
-- scheduling: mode SCORE (budget-spend toward a target achievement%)
----------------------------------------------------------------
local TIER_COEF = { critical_perfect = 1.0, perfect = 1.0, top = 1.0, great = 0.8, good = 0.5, miss = 0.0 }
local TIER_LOSS_DESC = { "miss", "good", "great" } -- biggest loss first, budget-efficient best-fit

local function shuffled_indices(n)
	local idx = table.create(n)
	for i = 1, n do
		idx[i] = i
	end
	for i = n, 2, -1 do
		local j = math.random(i)
		idx[i], idx[j] = idx[j], idx[i]
	end
	return idx
end

local function build_schedule_by_target(session)
	local notes = session.notes
	local n = #notes
	local total_weight = session.score.totalWeight
	if total_weight <= 0 or n == 0 then
		return
	end

	local target_pct = math.clamp(CONFIG.TARGET_ACHIEVEMENT, 0, orbit_judge.MAX_ACHIEVEMENT)
	local target_earned = (target_pct / orbit_judge.MAX_ACHIEVEMENT) * total_weight
	local budget = math.max(0, total_weight - target_earned)

	local active_loss_tiers = { "great", "good" }
	if CONFIG.ALLOW_MISSES then
		table.insert(active_loss_tiers, "miss")
	end

	local tier = {}
	local loss_used = 0
	local order = shuffled_indices(n)

	for i = 1, n do
		local idx = order[i]
		local w = notes[idx].cfg.scoreWeight
		for _, t in TIER_LOSS_DESC do
			if table.find(active_loss_tiers, t) then
				local loss = w * (1 - TIER_COEF[t])
				if loss_used + loss <= budget + 1e-9 then
					tier[idx] = t
					loss_used += loss
					break
				end
			end
		end
	end

	local filler_tier = CONFIG.PURE_CRIT and "critical_perfect" or "top"
	for i, note in notes do
		score_schedule[note] = tier[i] or filler_tier
	end
end

----------------------------------------------------------------
-- scheduling: mode NOTES (exact counts)
----------------------------------------------------------------
local TIER_ORDER = { "miss", "good", "great", "perfect", "critical_perfect" }

local function build_schedule_by_counts(session)
	local notes = session.notes
	local n = #notes
	if n == 0 then
		return
	end

	local requested = {}
	for _, t in TIER_ORDER do
		requested[t] = math.max(0, math.floor(tonumber(CONFIG.COUNTS[t]) or 0))
	end

	local requested_total = 0
	for _, t in TIER_ORDER do
		requested_total += requested[t]
	end
	if requested_total > n then
		local i = #TIER_ORDER
		while requested_total > n and i >= 1 do
			local t = TIER_ORDER[i]
			local cut = math.min(requested[t], requested_total - n)
			requested[t] -= cut
			requested_total -= cut
			i -= 1
		end
	end

	local order = shuffled_indices(n)
	local cursor = 1
	for _, t in TIER_ORDER do
		for _ = 1, requested[t] do
			score_schedule[notes[order[cursor]]] = t
			cursor += 1
		end
	end
	for i = cursor, n do
		score_schedule[notes[order[i]]] = "critical_perfect"
	end
end

local function build_score_schedule(session)
	table.clear(score_schedule)
	if CONFIG.MODE == "notes" then
		build_schedule_by_counts(session)
	else
		build_schedule_by_target(session)
	end
end

----------------------------------------------------------------
-- tier -> authentic result resolution (shared by both modes)
----------------------------------------------------------------
-- [lo, hi) abs-ms window per logic family per tier, from OrbitJudge.classify's own thresholds.
-- tap/hold: crit<16.667, perfect<50, great<100, good<150 (earlyMs=lateMs=150, symmetric).
-- touch/touch_hold: crit<150, perfect<200, great<250, good<316.667 (earlyMs=150, lateMs=316.667
-- -- ASYMMETRIC, see the FAST-side clamp below).
-- "top" = cosmetic score-mode filler only (PURE_CRIT=false): spans BOTH critical_perfect and
-- perfect's real ranges so the label splits naturally instead of being forced one or the other.
-- never used by notes mode -- that mode's "critical_perfect" count always uses the narrow window.
local TIER_WINDOWS = {
	tap = { critical_perfect = { 0, 16.6 }, perfect = { 16.7, 49.9 }, great = { 50, 99.9 }, good = { 100, 149.9 }, top = { 0, 49.9 } },
	hold = { critical_perfect = { 0, 16.6 }, perfect = { 16.7, 49.9 }, great = { 50, 99.9 }, good = { 100, 149.9 }, top = { 0, 49.9 } },
	touch = { critical_perfect = { 0, 149.9 }, perfect = { 150, 199.9 }, great = { 200, 249.9 }, good = { 250, 316.6 }, top = { 0, 199.9 } },
	touch_hold = { critical_perfect = { 0, 149.9 }, perfect = { 150, 199.9 }, great = { 200, 249.9 }, good = { 250, 316.6 }, top = { 0, 199.9 } },
}

local function resolve_tier_result(note, tier)
	local logic = orbit_judge.NOTE_TYPE_CONFIG[note.type].logic
	local ref = orbit_judge.REFERENCE_JUDGMENT[logic]

	if tier == "miss" then
		return { result = "miss", timingErrorMs = ref.lateMs, direction = "LATE", noteType = note.type, logic = logic }
	end

	local window = TIER_WINDOWS[logic][tier]
	local lo, hi = window[1], window[2]

	-- FAST (negative) past earlyMs gets rejected by classify (nil), which used to fall back to
	-- ms=0 -- always "critical_perfect" on touch logic -- silently promoting the scheduled tier.
	-- clamp FAST to what fits under earlyMs; force LATE-only when the whole window doesn't fit
	-- (every touch-family great/good/perfect window).
	local fast_hi = math.min(hi, ref.earlyMs - 0.1)
	local can_be_fast = fast_hi >= lo
	local sign = (can_be_fast and math.random() < 0.5) and -1 or 1
	local abs_ms = sign == -1 and (lo + math.random() * (fast_hi - lo)) or (lo + math.random() * (hi - lo))
	local ms = sign * abs_ms

	local result = original_classify(note, ms)
	if not result then
		result = original_classify(note, sign * math.min(math.max(lo, 0.1), ref.earlyMs - 0.1))
	end
	return result
end

orbit_judge.classify = function(note, error_ms)
	if not autoplay_enabled or is_destroyed then
		return original_classify(note, error_ms)
	end
	return resolve_tier_result(note, score_schedule[note] or "critical_perfect")
end

----------------------------------------------------------------
-- session capture
----------------------------------------------------------------
original_new_session = hookfunction(orbit_judge.newSession, function(notes)
	local session = original_new_session(notes)
	live_session = session
	active_holds = {}
	fired_ids = {}
	forced_pointer_active = false
	forced_hit_held = false
	forced_aim = nil

	if autoplay_enabled then
		build_score_schedule(session)
	end
	if update_projection then
		task.spawn(update_projection) -- newSession runs on the game's calling thread, which lacks
		-- the Instance capability; task.spawn drops this onto your own executor thread before
		-- touching projection_label
	end

	local mt = getmetatable(session)

	local base_set_sector = mt.setPointerSector
	mt.setPointerSector = function(self, sector, time, aim)
		if autoplay_enabled and not is_destroyed and forced_pointer_active then
			return base_set_sector(self, forced_sector, time, forced_aim)
		end
		return base_set_sector(self, sector, time, aim)
	end

	local base_set_inactive = mt.setPointerInactive
	mt.setPointerInactive = function(self)
		if autoplay_enabled and not is_destroyed and forced_pointer_active then
			return base_set_sector(self, forced_sector, session.lastTime or 0, forced_aim)
		end
		return base_set_inactive(self)
	end

	local base_set_hit_held = mt.setHitHeld
	mt.setHitHeld = function(self, value)
		if autoplay_enabled and not is_destroyed and forced_pointer_active then
			return base_set_hit_held(self, forced_hit_held)
		end
		return base_set_hit_held(self, value)
	end

	return session
end)

----------------------------------------------------------------
-- autoplay driver
----------------------------------------------------------------
local function reset_forced_state()
	active_holds = {}
	forced_pointer_active = false
	forced_hit_held = false
	forced_aim = nil
	if live_session then
		pcall(function()
			live_session:setPointerInactive()
			live_session:setHitHeld(false)
		end)
	end
end

local function autoplay_tick()
	if not autoplay_enabled or is_destroyed then
		return
	end

	local session = live_session
	if not session or session.finished then
		return
	end

	local now = session.lastTime
	if not now then
		return
	end

	for id, h in pairs(active_holds) do
		if now >= h.end_time + CONFIG.HOLD_RELEASE_SLACK then
			active_holds[id] = nil
		end
	end

	local hold_list = {}
	for _, h in pairs(active_holds) do
		table.insert(hold_list, h)
	end
	local hold_count = #hold_list

	if hold_count > 0 then
		forced_pointer_active = true
		forced_hit_held = true
		forced_aim = nil

		if hold_count == 2 then
			-- two adjacent holds share one pointer via the real AIM_HALF_DEG side mechanic
			local lane_count = orbit_judge.LANE_COUNT
			local a, b = hold_list[1].sector, hold_list[2].sector
			local fwd_diff = (b - a) % lane_count
			if fwd_diff == 1 then
				forced_sector, forced_aim = a, 1
			elseif fwd_diff == lane_count - 1 then
				forced_sector, forced_aim = b, 1
			else
				local tick_index = math.floor(now / 0.016)
				forced_sector = hold_list[(tick_index % hold_count) + 1].sector
			end
		else
			local tick_index = math.floor(now / 0.016)
			forced_sector = hold_list[(tick_index % hold_count) + 1].sector
		end

		session:setPointerSector(forced_sector, now, forced_aim)
	else
		forced_pointer_active = false
		forced_hit_held = false
		forced_aim = nil
	end

	for i = session.scanFrom, #session.notes do
		local note = session.notes[i]
		if note.state.status ~= "pending" or fired_ids[note] then
			continue
		end
		local dt = note.hitTime - now
		if dt > CONFIG.LOOKAHEAD_SEC then
			break
		end
		if dt > 0 then
			continue
		end
		-- fire regardless of how overdue, as long as status is still "pending" -- a lag spike
		-- used to hand the note to the engine's own uncontrolled timeout-miss path instead.

		fired_ids[note] = true
		local tier = score_schedule[note] or "critical_perfect"

		-- miss-tier holds bypass accept()/beginHold(): beginHold's coverage math can spuriously
		-- upgrade a scheduled miss if hadHoldOn flips true from another concurrently-forced
		-- hold sharing this note's sector mid-tick. finalize() has no coverage path to escape.
		if note.cfg.kind == "hold" and tier == "miss" then
			note.state.status = "missed"
			session:finalize(note, resolve_tier_result(note, "miss"), now)
			continue
		end

		local result = orbit_judge.classify(note, (now - note.hitTime) * 1000)
		if not result then
			continue
		end
		session:accept(note, result, now, now)

		if note.cfg.kind == "hold" then
			local end_time = note.hitTime + note.duration
			if tier == "good" then
				-- release early so coverage lands in finishHold's band that keeps "good" "good"
				end_time = note.hitTime + note.duration * CONFIG.GOOD_HOLD_RELEASE_FRACTION
			end
			-- every other label passes through finishHold unchanged at full coverage
			active_holds[note] = { sector = note.sector, end_time = end_time }
		end
	end
end

connection = run_service.Heartbeat:Connect(autoplay_tick)

----------------------------------------------------------------
-- safe mode: patch outgoing "start" request (practice=true), spoof incoming response (token=0)
----------------------------------------------------------------
old_namecall = hookmetamethod(game, "__namecall", function(self, ...)
	local args = { ... }
	local method = getnamecallmethod()

	if safe_mode_enabled and not is_destroyed and self == orbit_remote and method == "InvokeServer" then
		local action = args[1]
		if action == "start" and typeof(args[2]) == "table" then
			local patched_request = table.clone(args[2])
			patched_request.practice = true

			local result = table.pack(old_namecall(self, action, patched_request))
			if typeof(result[1]) == "table" then
				local spoofed = table.clone(result[1])
				spoofed.token = 0
				result[1] = spoofed
			end
			return table.unpack(result, 1, result.n)
		end
	end

	return old_namecall(self, ...)
end)

----------------------------------------------------------------
-- UI
----------------------------------------------------------------
local gui = Instance.new("ScreenGui")
gui.Name = "OrbitAutoPlayGui"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.DisplayOrder = 10000
local ok_parent = pcall(function()
	gui.Parent = game:GetService("CoreGui")
end)
if not ok_parent then
	gui.Parent = players.LocalPlayer:WaitForChild("PlayerGui")
end

local frame = Instance.new("Frame")
frame.Name = "Main"
frame.Size = UDim2.fromOffset(250, 0)
frame.AutomaticSize = Enum.AutomaticSize.Y
frame.Position = UDim2.fromOffset(20, 180)
frame.BackgroundColor3 = Color3.fromRGB(25, 25, 35)
frame.BorderSizePixel = 0
frame.Active = true
frame.Parent = gui
Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 10)

local title_bar = Instance.new("Frame")
title_bar.Size = UDim2.new(1, 0, 0, 20)
title_bar.BackgroundColor3 = Color3.fromRGB(40, 40, 55)
title_bar.BorderSizePixel = 0
title_bar.Active = true
title_bar.Parent = frame
Instance.new("UICorner", title_bar).CornerRadius = UDim.new(0, 10)

local title_label = Instance.new("TextLabel")
title_label.Size = UDim2.new(1, -72, 1, 0)
title_label.Position = UDim2.fromOffset(10, 0)
title_label.BackgroundTransparency = 1
title_label.Text = "Orbit AutoPlay"
title_label.TextColor3 = Color3.new(1, 1, 1)
title_label.Font = Enum.Font.GothamBold
title_label.TextSize = 9
title_label.TextXAlignment = Enum.TextXAlignment.Left
title_label.Parent = title_bar

local function make_title_button(text, pos_x)
	local b = Instance.new("TextButton")
	b.Size = UDim2.fromOffset(18, 16)
	b.Position = UDim2.new(1, pos_x, 0.5, -12)
	b.BackgroundColor3 = Color3.fromRGB(55, 55, 70)
	b.Text = text
	b.TextColor3 = Color3.new(1, 1, 1)
	b.Font = Enum.Font.GothamBold
	b.TextSize = 9
	b.Parent = title_bar
	Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
	return b
end

local minimize_button = make_title_button("_", -44)
local destroy_button = make_title_button("X", -22)

local body = Instance.new("Frame")
body.Size = UDim2.new(1, -12, 0, 0)
body.AutomaticSize = Enum.AutomaticSize.Y
body.Position = UDim2.fromOffset(8, 38)
body.BackgroundTransparency = 1
body.Parent = frame

local layout = Instance.new("UIListLayout")
layout.Padding = UDim.new(0, 3)
layout.Parent = body

local body_pad = Instance.new("UIPadding")
body_pad.PaddingBottom = UDim.new(0, 8)
body_pad.Parent = body

local function make_button(parent, text, height)
	local b = Instance.new("TextButton")
	b.Size = UDim2.new(1, 0, 0, height or 17)
	b.BackgroundColor3 = Color3.fromRGB(55, 55, 70)
	b.Text = text
	b.TextColor3 = Color3.new(1, 1, 1)
	b.Font = Enum.Font.GothamBold
	b.TextSize = 9
	b.Parent = parent
	Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
	return b
end

-- a labeled row: fixed-width label to the left, textbox filling the rest. fixes "which box is
-- which" once a value isn't "" anymore -- placeholder text disappears the moment you type.
local function make_labeled_box(parent, label_text, default_text)
	local row = Instance.new("Frame")
	row.Size = UDim2.new(1, 0, 0, 16)
	row.BackgroundTransparency = 1
	row.Parent = parent

	local label = Instance.new("TextLabel")
	label.Size = UDim2.new(0, 48, 1, 0)
	label.BackgroundTransparency = 1
	label.Text = label_text
	label.TextColor3 = Color3.new(1, 1, 1)
	label.Font = Enum.Font.Gotham
	label.TextSize = 9
	label.TextXAlignment = Enum.TextXAlignment.Left
	label.Parent = row

	local box = Instance.new("TextBox")
	box.Size = UDim2.new(1, -52, 1, 0)
	box.Position = UDim2.fromOffset(52, 0)
	box.BackgroundColor3 = Color3.fromRGB(45, 45, 58)
	box.TextColor3 = Color3.new(1, 1, 1)
	box.Text = default_text
	box.Font = Enum.Font.Gotham
	box.TextSize = 9
	box.ClearTextOnFocus = false
	box.Parent = row
	Instance.new("UICorner", box).CornerRadius = UDim.new(0, 6)

	return box
end

-- mode row (mutually exclusive -- controls which column's Apply actually schedules)
local mode_row = Instance.new("Frame")
mode_row.Size = UDim2.new(1, 0, 0, 18)
mode_row.BackgroundTransparency = 1
mode_row.LayoutOrder = 1
mode_row.Parent = body
local mode_layout = Instance.new("UIListLayout")
mode_layout.FillDirection = Enum.FillDirection.Horizontal
mode_layout.Padding = UDim.new(0, 3)
mode_layout.Parent = mode_row

local score_mode_button = Instance.new("TextButton")
score_mode_button.Size = UDim2.new(0.5, -3, 1, 0)
score_mode_button.Text = "Target Score"
score_mode_button.Font = Enum.Font.GothamBold
score_mode_button.TextSize = 9
score_mode_button.TextColor3 = Color3.new(1, 1, 1)
score_mode_button.Parent = mode_row
Instance.new("UICorner", score_mode_button).CornerRadius = UDim.new(0, 6)

local notes_mode_button = Instance.new("TextButton")
notes_mode_button.Size = UDim2.new(0.5, -3, 1, 0)
notes_mode_button.Text = "Target Notes"
notes_mode_button.Font = Enum.Font.GothamBold
notes_mode_button.TextSize = 9
notes_mode_button.TextColor3 = Color3.new(1, 1, 1)
notes_mode_button.Parent = mode_row
Instance.new("UICorner", notes_mode_button).CornerRadius = UDim.new(0, 6)

-- landscape row: both columns always visible, mode toggle above decides which Apply counts.
-- AutomaticSize on everything here -- a fixed shared height was too short for the 5-row Notes
-- column and the overflow rendered past its own box with nothing to clip it.
local columns_row = Instance.new("Frame")
columns_row.Size = UDim2.new(1, 0, 0, 0)
columns_row.AutomaticSize = Enum.AutomaticSize.Y
columns_row.BackgroundTransparency = 1
columns_row.LayoutOrder = 2
columns_row.Parent = body
local columns_layout = Instance.new("UIListLayout")
columns_layout.FillDirection = Enum.FillDirection.Horizontal
columns_layout.Padding = UDim.new(0, 4)
columns_layout.Parent = columns_row

-- a bordered box: visible UIStroke seam, used for both mode columns and the safe/autoplay block
local function make_bordered_box(parent, size, stroke_color)
	local box = Instance.new("Frame")
	box.Size = size
	box.AutomaticSize = Enum.AutomaticSize.Y
	box.BackgroundColor3 = Color3.fromRGB(32, 32, 44)
	box.Parent = parent
	Instance.new("UICorner", box).CornerRadius = UDim.new(0, 8)
	local stroke = Instance.new("UIStroke")
	stroke.Color = stroke_color
	stroke.Thickness = 1.5
	stroke.Parent = box
	local pad = Instance.new("UIPadding")
	pad.PaddingTop, pad.PaddingBottom = UDim.new(0, 3), UDim.new(0, 3)
	pad.PaddingLeft, pad.PaddingRight = UDim.new(0, 3), UDim.new(0, 3)
	pad.Parent = box
	local list = Instance.new("UIListLayout")
	list.Padding = UDim.new(0, 2)
	list.Parent = box
	return box
end

local MODE_BORDER_COLOR = Color3.fromRGB(90, 95, 120)
local SAFE_BORDER_COLOR = Color3.fromRGB(40, 170, 90)

local function make_column(header_text)
	local column = make_bordered_box(columns_row, UDim2.new(0.5, -5, 0, 0), MODE_BORDER_COLOR)

	local header = Instance.new("TextLabel")
	header.Size = UDim2.new(1, 0, 0, 20)
	header.BackgroundTransparency = 1
	header.Text = header_text
	header.TextColor3 = Color3.fromRGB(180, 180, 200)
	header.Font = Enum.Font.GothamBold
	header.TextSize = 9
	header.TextXAlignment = Enum.TextXAlignment.Left
	header.Parent = column

	return column
end

local score_column = make_column("Target Score")
local target_box = make_labeled_box(score_column, "Score", tostring(CONFIG.TARGET_ACHIEVEMENT))
local allow_miss_button = make_button(score_column, "Allow Misses: OFF")
local pure_crit_button = make_button(score_column, "Force Pure C.Perfect: ON")
pure_crit_button.BackgroundColor3 = Color3.fromRGB(40, 170, 90)
local score_apply_button = make_button(score_column, "Apply")

local notes_column = make_column("Target Notes")
local count_boxes = {}
local NOTES_LABELS = { miss = "Miss", good = "Good", great = "Great", perfect = "Perfect", critical_perfect = "C.Perfect" }
for _, t in TIER_ORDER do
	count_boxes[t] = make_labeled_box(notes_column, NOTES_LABELS[t], tostring(CONFIG.COUNTS[t]))
end
local notes_apply_button = make_button(notes_column, "Apply")

-- safe mode + autoplay: GLOBAL toggles (cover either mode), own full-width row under both
-- columns -- not nested inside Target Score, which only clipped it and read as score-only.
local safe_autoplay_row = Instance.new("Frame")
safe_autoplay_row.Size = UDim2.new(1, 0, 0, 0)
safe_autoplay_row.AutomaticSize = Enum.AutomaticSize.Y
safe_autoplay_row.BackgroundTransparency = 1
safe_autoplay_row.LayoutOrder = 3
safe_autoplay_row.Parent = body
local safe_autoplay_box = make_bordered_box(safe_autoplay_row, UDim2.new(1, 0, 0, 0), SAFE_BORDER_COLOR)

local safe_button = make_button(safe_autoplay_box, "SAFE MODE: OFF")
safe_button.MouseButton1Click:Connect(function()
	safe_mode_enabled = not safe_mode_enabled
	safe_button.Text = safe_mode_enabled and "SAFE MODE: ON" or "SAFE MODE: OFF"
	safe_button.BackgroundColor3 = safe_mode_enabled and Color3.fromRGB(40, 170, 90) or Color3.fromRGB(55, 55, 70)
end)

local autoplay_button = make_button(safe_autoplay_box, "AUTOPLAY: ON")
autoplay_button.BackgroundColor3 = Color3.fromRGB(40, 170, 90)
autoplay_button.MouseButton1Click:Connect(function()
	autoplay_enabled = not autoplay_enabled
	autoplay_button.Text = autoplay_enabled and "AUTOPLAY: ON" or "AUTOPLAY: OFF"
	autoplay_button.BackgroundColor3 = autoplay_enabled and Color3.fromRGB(40, 170, 90) or Color3.fromRGB(170, 45, 45)
	if not autoplay_enabled then
		reset_forced_state()
	end
end)

local projection_label = Instance.new("TextLabel")
projection_label.Size = UDim2.new(1, 0, 0, 14)
projection_label.BackgroundTransparency = 1
projection_label.Text = "Score Projection: --"
projection_label.TextColor3 = Color3.fromRGB(180, 180, 200)
projection_label.Font = Enum.Font.Gotham
projection_label.TextSize = 9
projection_label.TextXAlignment = Enum.TextXAlignment.Left
projection_label.LayoutOrder = 4
projection_label.Parent = body

-- projection reads whatever is CURRENTLY scheduled (score_schedule), so it reflects either
-- mode -- recomputed after every Apply / mode / Force Pure C.Perfect toggle that rebuilds it.
update_projection = function()
	if not live_session or live_session.finished then
		projection_label.Text = "Score Projection: --"
		return
	end
	local total_weight = live_session.score.totalWeight
	if not total_weight or total_weight <= 0 then
		projection_label.Text = "Score Projection: --"
		return
	end
	local earned = 0
	for _, note in live_session.notes do
		local t = score_schedule[note] or "critical_perfect"
		earned += note.cfg.scoreWeight * (TIER_COEF[t] or 0)
	end
	local pct = (earned / total_weight) * orbit_judge.MAX_ACHIEVEMENT
	projection_label.Text = string.format("Score Projection: %.4f%%", pct)
end

local function refresh_mode_buttons()
	local on_color, off_color = Color3.fromRGB(80, 90, 200), Color3.fromRGB(55, 55, 70)
	score_mode_button.BackgroundColor3 = CONFIG.MODE == "score" and on_color or off_color
	notes_mode_button.BackgroundColor3 = CONFIG.MODE == "notes" and on_color or off_color
end
refresh_mode_buttons()

local function rebuild_and_refresh()
	if live_session and not live_session.finished then
		build_score_schedule(live_session)
	end
	update_projection()
end

score_mode_button.MouseButton1Click:Connect(function()
	CONFIG.MODE = "score"
	refresh_mode_buttons()
	rebuild_and_refresh()
end)
notes_mode_button.MouseButton1Click:Connect(function()
	CONFIG.MODE = "notes"
	refresh_mode_buttons()
	rebuild_and_refresh()
end)

allow_miss_button.MouseButton1Click:Connect(function()
	CONFIG.ALLOW_MISSES = not CONFIG.ALLOW_MISSES
	allow_miss_button.Text = CONFIG.ALLOW_MISSES and "Allow Misses: ON" or "Allow Misses: OFF"
	allow_miss_button.BackgroundColor3 = CONFIG.ALLOW_MISSES and Color3.fromRGB(170, 120, 40) or Color3.fromRGB(55, 55, 70)
end)

pure_crit_button.MouseButton1Click:Connect(function()
	CONFIG.PURE_CRIT = not CONFIG.PURE_CRIT
	pure_crit_button.Text = CONFIG.PURE_CRIT and "Force Pure C.Perfect: ON" or "Force Pure C.Perfect: OFF"
	pure_crit_button.BackgroundColor3 = CONFIG.PURE_CRIT and Color3.fromRGB(40, 170, 90) or Color3.fromRGB(55, 55, 70)
	rebuild_and_refresh()
end)

score_apply_button.MouseButton1Click:Connect(function()
	CONFIG.TARGET_ACHIEVEMENT = math.clamp(tonumber(target_box.Text) or CONFIG.TARGET_ACHIEVEMENT, 0, orbit_judge.MAX_ACHIEVEMENT)
	target_box.Text = tostring(CONFIG.TARGET_ACHIEVEMENT)
	rebuild_and_refresh()
end)

notes_apply_button.MouseButton1Click:Connect(function()
	for _, t in TIER_ORDER do
		CONFIG.COUNTS[t] = math.max(0, math.floor(tonumber(count_boxes[t].Text) or 0))
		count_boxes[t].Text = tostring(CONFIG.COUNTS[t])
	end
	rebuild_and_refresh()
end)

-- minimize
local minimized = false
minimize_button.MouseButton1Click:Connect(function()
	minimized = not minimized
	body.Visible = not minimized
	if minimized then
		frame.AutomaticSize = Enum.AutomaticSize.None
		frame.Size = UDim2.fromOffset(frame.AbsoluteSize.X, 20)
	else
		frame.AutomaticSize = Enum.AutomaticSize.Y
	end
end)

-- drag (title bar) -- tracked on UserInputService so the drag survives the pointer crossing
-- over any other GUI object mid-move; title_bar-local InputChanged dies the instant that happens
local user_input = game:GetService("UserInputService")
do
	local dragging, drag_input_type, drag_start, start_pos = false, nil, nil, nil

	title_bar.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			drag_input_type = input.UserInputType
			drag_start = input.Position
			start_pos = frame.Position
		end
	end)

	user_input.InputChanged:Connect(function(input)
		if dragging and input.UserInputType == drag_input_type then
			local delta = input.Position - drag_start
			frame.Position = UDim2.fromOffset(start_pos.X.Offset + delta.X, start_pos.Y.Offset + delta.Y)
		end
	end)

	user_input.InputEnded:Connect(function(input)
		if dragging and input.UserInputType == drag_input_type then
			dragging = false
		end
	end)
end

----------------------------------------------------------------
-- destroy: turn off every hook before tearing down the UI
----------------------------------------------------------------
local function teardown()
	if is_destroyed then
		return
	end
	is_destroyed = true
	autoplay_enabled = false
	safe_mode_enabled = false

	if connection then
		connection:Disconnect()
		connection = nil
	end
	reset_forced_state()

	if original_new_session then
		pcall(function()
			hookfunction(orbit_judge.newSession, original_new_session)
		end)
	end
	orbit_judge.classify = original_classify

	if old_namecall then
		pcall(function()
			hookmetamethod(game, "__namecall", old_namecall)
		end)
	end

	gui:Destroy()
	_G.stop_orbit_autoplay = nil
end

destroy_button.MouseButton1Click:Connect(teardown)
_G.stop_orbit_autoplay = teardown
