--!nolint
--[=[
	==========================================================================
	PINKU AUDIO RIPPER  v1.0.1
	Pinku Audio Ripper by MikePinku (github.com/pinkythegawd) — based on
	Roblox Audio Logger by Edge
	==========================================================================

	Scans the running place for every Sound asset, lists them in a draggable
	GUI, and — when running under an executor — exports the REAL binary audio
	files to disk. Under Roblox Studio (no filesystem globals)
	it degrades gracefully to a URL list + manifest you can copy or print.

	Carried over from Edge's Audio Logger:
	  • sound-id extraction order & hash-ID ("&hash=" / "&0hash=") handling
	  • default engine-sound ignore list (extended)
	  • dedupe-by-SoundId, scoped scans (All / Workspace / Lighting /
	    SoundService), gated auto-scan
	  • row anatomy (checkbox toggle, per-row ID/NAME StringValues, info panel
	    with Copy + Looped "SampleSound" preview, Volume 5)
	  • draggable frame, SetCore SendNotification toasts
	  • GetObjects("rbxassetid://01997056190").PopupFrame.PopupFrame loader
	    retained as a FALLBACK — the GUI is now built natively with
	    Instance.new, so there is no external asset dependency

	New in this rewrite:
	  • real binary export via assetdelivery, magic-byte container detection,
	    collision-safe filenames, manifest.json + urls.txt
	  • throttled, cached, retrying GetProductInfo name resolution
	  • worker-pool concurrency, backoff on 429/5xx, stop button
	  • pcall around every yield / HTTP / filesystem / API call
==========================================================================
]=]

-- ==========================================================================
-- CONFIG — every tunable in one place
-- ==========================================================================

local CONFIG = {
	Version = "1.0.1",
	ScriptName = "Pinku Audio Ripper",
	Lineage = "Pinku Audio Ripper by MikePinku (github.com/pinkythegawd) — based on Roblox Audio Logger by Edge",

	-- appearance ------------------------------------------------------------
	PanelWidth = 420,
	PanelHeight = 320,
	Accent = Color3.fromRGB(255, 79, 163), -- #FF4FA3
	Background = Color3.fromRGB(18, 18, 24),
	Panel = Color3.fromRGB(26, 26, 34),
	Control = Color3.fromRGB(38, 38, 50),
	ControlHover = Color3.fromRGB(52, 52, 68),
	Text = Color3.fromRGB(235, 235, 240),
	TextDim = Color3.fromRGB(150, 150, 165),
	RowHeight = 22,

	-- behavior ---------------------------------------------------------------
	MaxEntries = 5000, -- hard cap on listed sounds; one-time warning toast
	AutoScanDefault = false,
	FilterDebounceMs = 250,
	NameTruncateLen = 60, -- filename basename cap (excluding id/ext)
	FilenameCollisionCap = 100, -- iterative resolver cap (defect fix: no recursion)

	-- metadata lookup throttling (GetProductInfo is rate-limited) -------------
	ProductInfoMaxInFlight = 3,
	ProductInfoSpacingMs = 200,
	ProductInfoRetries = 2,
	ProductInfoRetryBackoffMs = 300, -- doubled per retry

	-- export ------------------------------------------------------------------
	DownloadConcurrency = 4, -- parallel workers in the export pool
	MaxDownloadAttempts = 5,
	RetryBackoffMs = { 250, 500, 1000, 2000, 4000 }, -- 429/5xx ladder
	AssetUrl = "https://assetdelivery.roblox.com/v1/asset/?id=",
	OutputRoot = "PinkuAudioRipper",

	-- assets ------------------------------------------------------------------
	ToastIcon = "rbxassetid://176572847", -- Edge's toast icon, kept verbatim
	HashIcon = "rbxassetid://1453863294", -- fallback icon for hash entries
	LegacyGuiAsset = "rbxassetid://01997056190", -- Edge's GUI, fallback only
	SampleVolume = 5, -- Edge's preview volume, kept verbatim
}

-- Edge's ignore list, verbatim, then the modern extension.
local IGNORE_LIST = {
	-- original eight (verbatim)
	"rbxasset://sounds/action_get_up.mp3",
	"rbxasset://sounds/uuhhh.mp3",
	"rbxasset://sounds/action_falling.mp3",
	"rbxasset://sounds/action_jump.mp3",
	"rbxasset://sounds/action_jump_land.mp3",
	"rbxasset://sounds/impact_water.mp3",
	"rbxasset://sounds/action_swim.mp3",
	"rbxasset://sounds/action_footsteps_plastic.mp3",
	-- extension: more stock engine blips nobody wants ripped
	"rbxasset://sounds/electronicpingshort.wav",
	"rbxasset://sounds/button.wav",
	"rbxasset://sounds/snap.mp3",
	"rbxasset://sounds/bass.wav",
	"rbxasset://sounds/swoosh.wav",
	"rbxasset://sounds/victory.wav",
	"rbxasset://sounds/hit.wav",
}

-- ==========================================================================
-- NAMESPACE + SERVICES + CAPABILITIES
-- ==========================================================================

local Pinku = {} -- single local namespace; nothing leaks to _G

local Game = game
local Players = Game:GetService("Players") -- defect fix: GetService, not FindService
local StarterGui = Game:GetService("StarterGui")
local MarketplaceService = Game:GetService("MarketplaceService")
local UserInputService = Game:GetService("UserInputService")
local RunService = Game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer
local Connections = {} -- every connection we create, for clean teardown

local function trackConnection(conn)
	if conn then
		table.insert(Connections, conn)
	end
	return conn
end

local function disconnectAll()
	for _, conn in ipairs(Connections) do
		pcall(function()
			conn:Disconnect()
		end)
	end
	table.clear(Connections)
end

-- Optional executor globals, each behind a capability check.---------------
local function detectHttpRequest()
	if typeof(http_request) == "function" then
		return http_request
	end
	if typeof(request) == "function" then
		return request
	end
	if typeof(syn) == "table" and typeof(syn.request) == "function" then
		return syn.request
	end
	if typeof(http) == "table" and typeof(http.request) == "function" then
		return http.request
	end
	return nil
end

local HttpRequest = detectHttpRequest()
local WriteFile = (typeof(writefile) == "function") and writefile or nil
local MakeFolder = (typeof(makefolder) == "function") and makefolder or nil
local ReadFile = (typeof(readfile) == "function") and readfile or nil
local SetClipboard = (typeof(setclipboard) == "function") and setclipboard
	or (typeof(toclipboard) == "function" and toclipboard or nil)

-- EXECUTOR MODE: real files. STUDIO MODE: URL list + manifest text only.
local ExecutorMode = (WriteFile ~= nil) and (MakeFolder ~= nil) and (HttpRequest ~= nil)

-- ==========================================================================
-- UTIL
-- ==========================================================================

local function safeCall(fn, ...)
	local ok, a, b = pcall(fn, ...)
	if ok then
		return true, a, b
	end
	return false, a
end

local function notify(title, text, icon)
	pcall(function()
		StarterGui:SetCore("SendNotification", {
			Title = title,
			Text = text,
			Icon = icon or CONFIG.ToastIcon,
			Duration = 4,
		})
	end)
end

-- Windows/macOS/Linux hostile filename characters + control chars.
local function sanitizeFilename(name)
	name = tostring(name or "unknown")
	name = string.gsub(name, '[\\/%*%?"<>|%c]', "_")
	name = string.gsub(name, "%s+", " ")
	name = string.gsub(name, "[%.%s]+$", "") -- Windows hates trailing dots/spaces
	name = string.gsub(name, "^%s+", "")
	if #name == 0 then
		name = "unknown"
	end
	if #name > CONFIG.NameTruncateLen then
		name = string.sub(name, 1, CONFIG.NameTruncateLen)
	end
	return name
end

local function formatBytes(n)
	if n >= 1048576 then
		return string.format("%.1f MB", n / 1048576)
	elseif n >= 1024 then
		return string.format("%.1f KB", n / 1024)
	end
	return string.format("%d B", n)
end

-- Minimal JSON encoder: enough for our manifest (arrays of flat objects).
local function jsonEscape(s)
	return string.gsub(s, '[%c"\\]', function(c)
		if c == '"' then
			return '\\"'
		elseif c == "\\" then
			return "\\\\"
		elseif c == "\n" then
			return "\\n"
		elseif c == "\t" then
			return "\\t"
		elseif c == "\r" then
			return "\\r"
		end
		return string.format("\\u%04x", string.byte(c))
	end)
end

local function jsonEncode(value, forceArray)
	local t = typeof(value)
	if t == "string" then
		return '"' .. jsonEscape(value) .. '"'
	elseif t == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			return "null"
		-- integer check without math.type (absent in some executor sandboxes)
		elseif value == math.floor(value) and math.abs(value) < 2 ^ 53 then
			return string.format("%d", value)
		end
		return tostring(value)
	elseif t == "boolean" then
		return tostring(value)
	elseif t == "nil" then
		return "null"
	elseif t == "table" then
		local count = 0
		for _ in pairs(value) do
			count += 1
		end
		local isArray = forceArray == true or (count > 0 and count == #value)
		local parts = {}
		if isArray then
			for _, v in ipairs(value) do
				table.insert(parts, jsonEncode(v))
			end
			return "[" .. table.concat(parts, ",") .. "]"
		else
			for k, v in pairs(value) do
				table.insert(parts, '"' .. jsonEscape(tostring(k)) .. '":' .. jsonEncode(v))
			end
			return "{" .. table.concat(parts, ",") .. "}"
		end
	end
	return "null"
end

-- ==========================================================================
-- UI
-- ==========================================================================

local UI = {}

local Gui, MainFrame
local ListFrame, LogFrame, RowTemplate
local InfoPanel, InfoName, InfoId, InfoPath, ListenButton, CopyInfoButton
local AutoScanButton, FilterBox
local StateLabel, FoundLabel, CreditLabel
local ProgressFrame, ProgressFill, ProgressText
local ListTabButton, LogTabButton
local SampleSound = nil
local RowOrder = 0
local FilterToken = 0
local CurrentInfoEntry = nil

local function instance(class, props, parent)
	local inst = Instance.new(class)
	for k, v in pairs(props) do
		inst[k] = v
	end
	inst.Parent = parent
	return inst
end

local function corner(parent, radius)
	instance("UICorner", { CornerRadius = UDim.new(0, radius or 5) }, parent)
end

local function makeControl(class, parent, text, size, position)
	local c = instance(class, {
		Size = size,
		Position = position,
		BackgroundColor3 = CONFIG.Control,
		BorderSizePixel = 0,
		Text = text or "",
		TextColor3 = CONFIG.Text,
		Font = Enum.Font.GothamMedium,
		TextSize = 11,
		AutoButtonColor = class ~= "TextLabel",
	}, parent)
	corner(c, 4)
	trackConnection(c.MouseEnter:Connect(function()
		c.BackgroundColor3 = CONFIG.ControlHover
	end))
	trackConnection(c.MouseLeave:Connect(function()
		c.BackgroundColor3 = CONFIG.Control
	end))
	return c
end

-- Edge's drag pattern: InputBegan → InputChanged → UserInputService.InputChanged.
local function makeDraggable(frame, handle)
	local dragging, dragStart, startPos, dragInput
	trackConnection(handle.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
			input.Changed:Connect(function()
				if input.UserInputType == Enum.UserInputType.MouseButton1
					or input.UserInputType == Enum.UserInputType.Touch then
					dragging = false
				end
			end)
		end
	end))
	trackConnection(handle.InputChanged:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseMovement
			or input.UserInputType == Enum.UserInputType.Touch then
			dragInput = input
		end
	end))
	trackConnection(UserInputService.InputChanged:Connect(function(input)
		if dragging and dragInput
			and (input.UserInputType == Enum.UserInputType.MouseMovement
				or input.UserInputType == Enum.UserInputType.Touch) then
			local delta = input.Position - dragStart
			frame.Position = UDim2.new(
				startPos.X.Scale, startPos.X.Offset + delta.X,
				startPos.Y.Scale, startPos.Y.Offset + delta.Y
			)
		end
	end))
end

local function matchesFilter(entry, query)
	if query == "" then
		return true
	end
	local haystack = string.lower((entry.name or "") .. " " .. (entry.path or ""))
	return string.find(haystack, query, 1, true) ~= nil
end

function UI.ApplyFilter(rawQuery)
	local query = string.lower(tostring(rawQuery or ""))
	for _, entry in ipairs(Pinku.Entries) do
		if entry.row then
			entry.row.Visible = matchesFilter(entry, query)
		end
	end
end

local function isPinnedToBottom(list)
	-- Only auto-scroll when the user is already looking at the bottom.
	local ok, pinned = pcall(function()
		return list.CanvasPosition.Y + list.AbsoluteWindowSize.Y >= list.AbsoluteCanvasSize.Y - 14
	end)
	return ok and pinned or false
end

local function scrollToBottom(list)
	pcall(function()
		list.CanvasPosition = Vector2.new(0, math.max(0, list.AbsoluteCanvasSize.Y - list.AbsoluteWindowSize.Y))
	end)
end

function UI.RefreshCount()
	if FoundLabel then
		FoundLabel.Text = string.format("%d found", #Pinku.Entries)
	end
end

function UI.UpdateEntryName(entry)
	if entry.row and entry.row.Parent then
		entry.row.NameLabel.Text = entry.name
		entry.row.NAME.Value = entry.name
		entry.row.ID.Value = tostring(entry.id)
	end
	if CurrentInfoEntry == entry and InfoName then
		InfoName.Text = "Name: " .. entry.name
	end
end

function UI.AddRow(entry)
	local row = RowTemplate:Clone()
	entry.row = row
	-- FilterBox only exists in the native GUI; guard for the legacy fallback path
	row.Visible = matchesFilter(entry, string.lower((FilterBox and FilterBox.Text) or ""))
	row.LayoutOrder = RowOrder
	RowOrder += 1

	row.ID.Value = tostring(entry.id)
	row.NAME.Value = entry.name
	row.NameLabel.Text = entry.name

	if entry.isHash then
		row.CheckButton.Image = CONFIG.HashIcon
	end

	-- Edge's checkbox semantics: BackgroundTransparency 0 = selected, 1 = not.
	trackConnection(row.CheckButton.MouseButton1Click:Connect(function()
		entry.selected = not entry.selected
		row.CheckButton.BackgroundTransparency = entry.selected and 0 or 1
		row.CheckButton.BackgroundColor3 = CONFIG.Accent
	end))

	trackConnection(row.InfoButton.MouseButton1Click:Connect(function()
		UI.ShowInfo(entry)
	end))

	local pinned = isPinnedToBottom(ListFrame)
	row.Parent = ListFrame
	if pinned then
		scrollToBottom(ListFrame)
	end
end

function UI.RemoveRow(entry)
	if entry.row then
		pcall(function()
			entry.row:Destroy()
		end)
		entry.row = nil
	end
end

function UI.ShowInfo(entry)
	CurrentInfoEntry = entry
	UI.StopSample()
	InfoName.Text = "Name: " .. tostring(entry.name)
	InfoId.Text = "ID: " .. tostring(entry.soundId)
	InfoPath.Text = "Path: " .. tostring(entry.path)
	InfoPanel.Visible = true
	ListenButton.Text = "Listen"
end

function UI.HideInfo()
	UI.StopSample()
	InfoPanel.Visible = false
	CurrentInfoEntry = nil
end

function UI.StopSample()
	if SampleSound then
		pcall(function()
			SampleSound:Destroy()
		end)
		SampleSound = nil
	end
	if ListenButton then
		ListenButton.Text = "Listen"
	end
end

function UI.ToggleSample(entry)
	if SampleSound then
		UI.StopSample()
		return
	end
	if not entry then
		return
	end
	pcall(function()
		local playerGui = LocalPlayer:FindFirstChildOfClass("PlayerGui")
		if not playerGui then
			return
		end
		-- Edge's preview: Looped "SampleSound" in PlayerGui, Volume 5.
		local sound = Instance.new("Sound")
		sound.Name = "SampleSound"
		sound.SoundId = entry.soundId -- plays even for hash/engine ids (client-side)
		sound.Looped = true
		sound.Volume = CONFIG.SampleVolume
		sound.Parent = playerGui
		sound:Play()
		SampleSound = sound
		ListenButton.Text = "Stop"
	end)
end

function UI.ShowProgress(visible)
	ProgressFrame.Visible = visible
end

function UI.SetProgress(done, total, failed)
	pcall(function()
		local frac = total > 0 and math.clamp(done / total, 0, 1) or 0
		ProgressFill.Size = UDim2.fromScale(frac, 1)
		ProgressText.Text = string.format("%d / %d  (%d failed)", done, total, failed)
	end)
end

function UI.SetState(state)
	if StateLabel then
		StateLabel.Text = state
	end
end

function UI.SetAutoScanVisual(enabled)
	AutoScanButton.Text = "Auto-Scan: " .. (enabled and "ON" or "OFF")
	AutoScanButton.BackgroundColor3 = enabled and CONFIG.Accent or CONFIG.Control
	AutoScanButton.TextColor3 = enabled and Color3.new(1, 1, 1) or CONFIG.Text
end

function UI.SelectTab(which)
	ListFrame.Visible = which == "List"
	LogFrame.Visible = which == "Log"
	ListTabButton.BackgroundColor3 = which == "List" and CONFIG.Accent or CONFIG.Control
	LogTabButton.BackgroundColor3 = which == "Log" and CONFIG.Accent or CONFIG.Control
end

local LogBuffer = {}

function UI.Log(message)
	local line = os.date("%H:%M:%S") .. "  " .. tostring(message)
	table.insert(LogBuffer, line)
	if #LogBuffer > 400 then
		table.remove(LogBuffer, 1)
	end
	if LogFrame and LogFrame.Visible then
		local label = LogFrame:FindFirstChild("LogText")
		if label then
			label.Text = table.concat(LogBuffer, "\n")
		end
	end
	print("[Pinku Audio Ripper] " .. tostring(message))
end

function UI.FlushLog()
	local label = LogFrame and LogFrame:FindFirstChild("LogText")
	if label then
		label.Text = table.concat(LogBuffer, "\n")
	end
end

local function copyToClipboard(text, what)
	local ok = false
	if SetClipboard then
		ok = pcall(SetClipboard, text)
	end
	if ok then
		notify("Pinku Audio Ripper", what .. " copied to clipboard")
	else
		UI.Log("Clipboard unavailable — " .. what .. ":")
		UI.Log(text)
		notify("Pinku Audio Ripper", "Clipboard unavailable, printed to log", CONFIG.ToastIcon)
	end
end

-- Native GUI build; Edge's GetObjects loader kept strictly as a fallback.
local function buildGui()
	Gui = instance("ScreenGui", {
		Name = "PinkuAudioRipper",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		DisplayOrder = 999999,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	})

	MainFrame = instance("Frame", {
		Size = UDim2.fromOffset(CONFIG.PanelWidth, CONFIG.PanelHeight),
		Position = UDim2.new(0.5, -CONFIG.PanelWidth / 2, 0.5, -CONFIG.PanelHeight / 2),
		BackgroundColor3 = CONFIG.Background,
		BorderSizePixel = 0,
	}, Gui)
	corner(MainFrame, 8)

	-- title bar -------------------------------------------------------------
	local titleBar = instance("Frame", {
		Size = UDim2.new(1, 0, 0, 28),
		BackgroundColor3 = CONFIG.Panel,
		BorderSizePixel = 0,
	}, MainFrame)
	corner(titleBar, 8)
	instance("Frame", { -- square off the bar's bottom corners visually
		Size = UDim2.new(1, 0, 0, 10),
		Position = UDim2.new(0, 0, 1, -10),
		BackgroundColor3 = CONFIG.Panel,
		BorderSizePixel = 0,
	}, titleBar)

	instance("TextLabel", {
		Size = UDim2.fromOffset(220, 28),
		Position = UDim2.fromOffset(10, 0),
		BackgroundTransparency = 1,
		Text = CONFIG.ScriptName .. "  v" .. CONFIG.Version,
		TextColor3 = CONFIG.Accent,
		Font = Enum.Font.GothamBold,
		TextSize = 13,
		TextXAlignment = Enum.TextXAlignment.Left,
	}, titleBar)

	FoundLabel = instance("TextLabel", {
		Size = UDim2.fromOffset(140, 28),
		Position = UDim2.new(1, -364, 0, 0),
		BackgroundTransparency = 1,
		Text = "0 found",
		TextColor3 = CONFIG.TextDim,
		Font = Enum.Font.Gotham,
		TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Right,
	}, titleBar)

	local minimizeButton = makeControl("TextButton", titleBar, "–", UDim2.fromOffset(22, 22), UDim2.new(1, -66, 0, 3))
	local closeButton = makeControl("TextButton", titleBar, "X", UDim2.fromOffset(22, 22), UDim2.new(1, -28, 0, 3))
	closeButton.BackgroundColor3 = Color3.fromRGB(160, 40, 60)

	-- tabs -------------------------------------------------------------------
	ListTabButton = makeControl("TextButton", MainFrame, "List", UDim2.fromOffset(54, 20), UDim2.fromOffset(8, 32))
	LogTabButton = makeControl("TextButton", MainFrame, "Log", UDim2.fromOffset(54, 20), UDim2.fromOffset(66, 32))

	-- controls row A ----------------------------------------------------------
	AutoScanButton = makeControl("TextButton", MainFrame, "Auto-Scan: OFF", UDim2.fromOffset(84, 22), UDim2.fromOffset(8, 56))
	local scanAllButton = makeControl("TextButton", MainFrame, "Scan All", UDim2.fromOffset(60, 22), UDim2.fromOffset(96, 56))
	local scanWorkspaceButton = makeControl("TextButton", MainFrame, "Workspace", UDim2.fromOffset(74, 22), UDim2.fromOffset(160, 56))
	local scanLightingButton = makeControl("TextButton", MainFrame, "Lighting", UDim2.fromOffset(64, 22), UDim2.fromOffset(238, 56))
	local scanSoundServiceButton = makeControl("TextButton", MainFrame, "SoundService", UDim2.fromOffset(106, 22), UDim2.fromOffset(306, 56))

	-- controls row B ----------------------------------------------------------
	local exportSelectedButton = makeControl("TextButton", MainFrame, "Export Sel", UDim2.fromOffset(88, 22), UDim2.fromOffset(8, 82))
	exportSelectedButton.BackgroundColor3 = CONFIG.Accent
	exportSelectedButton.TextColor3 = Color3.new(1, 1, 1)
	local exportAllButton = makeControl("TextButton", MainFrame, "Export All", UDim2.fromOffset(70, 22), UDim2.fromOffset(100, 82))
	exportAllButton.BackgroundColor3 = CONFIG.Accent
	exportAllButton.TextColor3 = Color3.new(1, 1, 1)
	local stopButton = makeControl("TextButton", MainFrame, "Stop", UDim2.fromOffset(40, 22), UDim2.fromOffset(174, 82))
	local copyUrlsButton = makeControl("TextButton", MainFrame, "Copy URLs", UDim2.fromOffset(66, 22), UDim2.fromOffset(218, 82))
	local clearSelectedButton = makeControl("TextButton", MainFrame, "Clear Sel", UDim2.fromOffset(60, 22), UDim2.fromOffset(288, 82))
	local clearAllButton = makeControl("TextButton", MainFrame, "Clear All", UDim2.fromOffset(60, 22), UDim2.fromOffset(352, 82))

	-- filter -------------------------------------------------------------------
	FilterBox = instance("TextBox", {
		Size = UDim2.new(1, -16, 0, 20),
		Position = UDim2.fromOffset(8, 108),
		BackgroundColor3 = CONFIG.Control,
		BorderSizePixel = 0,
		PlaceholderText = "Filter by name or path…",
		PlaceholderColor3 = CONFIG.TextDim,
		Text = "",
		TextColor3 = CONFIG.Text,
		Font = Enum.Font.Gotham,
		TextSize = 11,
		ClearTextOnFocus = false,
	}, MainFrame)
	corner(FilterBox, 4)

	-- list ---------------------------------------------------------------------
	ListFrame = instance("ScrollingFrame", {
		Size = UDim2.new(1, -16, 0, 158),
		Position = UDim2.fromOffset(8, 132),
		BackgroundColor3 = CONFIG.Panel,
		BorderSizePixel = 0,
		ScrollBarThickness = 6,
		ScrollingDirection = Enum.ScrollingDirection.Y,
		CanvasSize = Vector2.new(0, math.huge), -- defect fix: was the bogus 40-digit literal
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
	}, MainFrame)
	corner(ListFrame, 4)
	instance("UIListLayout", {
		Padding = UDim.new(0, 2),
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, ListFrame)

	-- row template (hidden, cloned per result — Edge's anatomy preserved)
	RowTemplate = instance("Frame", {
		Size = UDim2.new(1, -8, 0, CONFIG.RowHeight),
		BackgroundColor3 = Color3.fromRGB(32, 32, 42),
		BorderSizePixel = 0,
		Visible = false,
	})
	corner(RowTemplate, 3)

	instance("StringValue", { Name = "ID", Value = "" }, RowTemplate)
	instance("StringValue", { Name = "NAME", Value = "" }, RowTemplate)

	instance("TextLabel", {
		Name = "NameLabel",
		Size = UDim2.new(1, -72, 1, 0),
		Position = UDim2.fromOffset(24, 0),
		BackgroundTransparency = 1,
		Text = "",
		TextColor3 = CONFIG.Text,
		Font = Enum.Font.Gotham,
		TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, RowTemplate)

	instance("ImageButton", {
		Name = "CheckButton",
		Size = UDim2.fromOffset(18, 18),
		Position = UDim2.fromOffset(2, 2),
		BackgroundColor3 = CONFIG.Accent,
		BackgroundTransparency = 1, -- 1 = unselected (Edge semantics)
		BorderSizePixel = 0,
		Image = "",
	}, RowTemplate)

	makeControl("TextButton", RowTemplate, "Info", UDim2.fromOffset(40, 16), UDim2.new(1, -44, 0, 3)).Name = "InfoButton"

	-- log -----------------------------------------------------------------------
	LogFrame = instance("ScrollingFrame", {
		Size = UDim2.new(1, -16, 0, 158),
		Position = UDim2.fromOffset(8, 132),
		BackgroundColor3 = CONFIG.Panel,
		BorderSizePixel = 0,
		ScrollBarThickness = 6,
		CanvasSize = Vector2.new(0, math.huge),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
		Visible = false,
	}, MainFrame)
	corner(LogFrame, 4)
	instance("TextLabel", {
		Name = "LogText",
		Size = UDim2.new(1, -12, 0, 0),
		Position = UDim2.fromOffset(6, 4),
		BackgroundTransparency = 1,
		Text = "",
		TextColor3 = CONFIG.TextDim,
		Font = Enum.Font.Code,
		TextSize = 10,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top,
		TextWrapped = true,
		AutomaticSize = Enum.AutomaticSize.Y,
	}, LogFrame)

	-- info panel ------------------------------------------------------------------
	InfoPanel = instance("Frame", {
		Size = UDim2.new(1, -16, 0, 92),
		Position = UDim2.fromOffset(8, 132),
		BackgroundColor3 = Color3.fromRGB(14, 14, 20),
		BorderSizePixel = 0,
		Visible = false,
		ZIndex = 5,
	}, MainFrame)
	corner(InfoPanel, 4)
	instance("UIStroke", { Color = CONFIG.Accent, Thickness = 1, Transparency = 0.4 }, InfoPanel)

	InfoName = instance("TextLabel", {
		Size = UDim2.new(1, -16, 0, 16),
		Position = UDim2.fromOffset(8, 6),
		BackgroundTransparency = 1,
		Text = "Name: -",
		TextColor3 = CONFIG.Text,
		Font = Enum.Font.GothamMedium,
		TextSize = 11,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		ZIndex = 6,
	}, InfoPanel)
	InfoId = instance("TextLabel", {
		Size = UDim2.new(1, -16, 0, 14),
		Position = UDim2.fromOffset(8, 24),
		BackgroundTransparency = 1,
		Text = "ID: -",
		TextColor3 = CONFIG.TextDim,
		Font = Enum.Font.Gotham,
		TextSize = 10,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		ZIndex = 6,
	}, InfoPanel)
	InfoPath = instance("TextLabel", {
		Size = UDim2.new(1, -16, 0, 14),
		Position = UDim2.fromOffset(8, 40),
		BackgroundTransparency = 1,
		Text = "Path: -",
		TextColor3 = CONFIG.TextDim,
		Font = Enum.Font.Gotham,
		TextSize = 10,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
		ZIndex = 6,
	}, InfoPanel)

	local infoCloseButton = makeControl("TextButton", InfoPanel, "Close", UDim2.fromOffset(46, 20), UDim2.new(1, -54, 1, -26))
	infoCloseButton.ZIndex = 6
	CopyInfoButton = makeControl("TextButton", InfoPanel, "Copy", UDim2.fromOffset(70, 20), UDim2.fromOffset(8, 66))
	CopyInfoButton.ZIndex = 6
	ListenButton = makeControl("TextButton", InfoPanel, "Listen", UDim2.fromOffset(70, 20), UDim2.fromOffset(84, 66))
	ListenButton.ZIndex = 6

	-- progress bar ------------------------------------------------------------------
	ProgressFrame = instance("Frame", {
		Size = UDim2.new(1, -16, 0, 14),
		Position = UDim2.new(1, -8, 0, -30),
		AnchorPoint = Vector2.new(1, 1),
		BackgroundColor3 = Color3.fromRGB(10, 10, 16),
		BorderSizePixel = 0,
		Visible = false,
	}, MainFrame)
	corner(ProgressFrame, 4)
	ProgressFill = instance("Frame", {
		Size = UDim2.fromScale(0, 1),
		BackgroundColor3 = CONFIG.Accent,
		BorderSizePixel = 0,
	}, ProgressFrame)
	corner(ProgressFill, 4)
	ProgressText = instance("TextLabel", {
		Size = UDim2.new(1, 0, 1, 0),
		BackgroundTransparency = 1,
		Text = "0 / 0  (0 failed)",
		TextColor3 = Color3.new(1, 1, 1),
		Font = Enum.Font.Gotham,
		TextSize = 10,
		ZIndex = 3,
	}, ProgressFrame)

	-- footer ----------------------------------------------------------------------------
	CreditLabel = instance("TextLabel", {
		Size = UDim2.new(1, -110, 0, 16),
		Position = UDim2.new(0, 8, 1, -17),
		BackgroundTransparency = 1,
		Text = "by MikePinku — github.com/pinkythegawd — based on Roblox Audio Logger by Edge",
		TextColor3 = CONFIG.TextDim,
		Font = Enum.Font.Gotham,
		TextSize = 9,
		TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, MainFrame)
	StateLabel = instance("TextLabel", {
		Size = UDim2.fromOffset(100, 16),
		Position = UDim2.new(1, -108, 1, -17),
		BackgroundTransparency = 1,
		Text = "Idle",
		TextColor3 = CONFIG.Text,
		Font = Enum.Font.GothamBold,
		TextSize = 9,
		TextXAlignment = Enum.TextXAlignment.Right,
	}, MainFrame)

	makeDraggable(MainFrame, titleBar)

	-- wiring -------------------------------------------------------------------------------
	closeButton.MouseButton1Click:Connect(function()
		Pinku.Shutdown()
	end)
	minimizeButton.MouseButton1Click:Connect(function()
		local collapsed = MainFrame.Size.Y.Offset <= 28
		MainFrame.Size = UDim2.fromOffset(
			CONFIG.PanelWidth,
			collapsed and CONFIG.PanelHeight or 28
		)
	end)
	ListTabButton.MouseButton1Click:Connect(function()
		UI.SelectTab("List")
	end)
	LogTabButton.MouseButton1Click:Connect(function()
		UI.SelectTab("Log")
		UI.FlushLog()
	end)
	AutoScanButton.MouseButton1Click:Connect(function()
		Pinku.SetAutoScan(not Pinku.AutoScanEnabled)
	end)
	scanAllButton.MouseButton1Click:Connect(function()
		Pinku.ScanContainer(Game, "All")
	end)
	scanWorkspaceButton.MouseButton1Click:Connect(function()
		Pinku.ScanContainer(Game:GetService("Workspace"), "Workspace")
	end)
	scanLightingButton.MouseButton1Click:Connect(function()
		Pinku.ScanContainer(Game:GetService("Lighting"), "Lighting")
	end)
	scanSoundServiceButton.MouseButton1Click:Connect(function()
		Pinku.ScanContainer(Game:GetService("SoundService"), "SoundService")
	end)
	exportSelectedButton.MouseButton1Click:Connect(function()
		Pinku.Export(true)
	end)
	exportAllButton.MouseButton1Click:Connect(function()
		Pinku.Export(false)
	end)
	stopButton.MouseButton1Click:Connect(function()
		Pinku.StopExport()
	end)
	copyUrlsButton.MouseButton1Click:Connect(function()
		Pinku.CopyUrls()
	end)
	clearSelectedButton.MouseButton1Click:Connect(function()
		Pinku.ClearSelected()
	end)
	clearAllButton.MouseButton1Click:Connect(function()
		Pinku.ClearAll()
	end)
	infoCloseButton.MouseButton1Click:Connect(function()
		UI.HideInfo() -- also destroys SampleSound, per Edge's behavior
	end)
	ListenButton.MouseButton1Click:Connect(function()
		UI.ToggleSample(CurrentInfoEntry)
	end)
	CopyInfoButton.MouseButton1Click:Connect(function()
		if CurrentInfoEntry then
			copyToClipboard(CurrentInfoEntry.soundId, "Sound ID")
		end
	end)

	-- filter with debounce
	trackConnection(FilterBox:GetPropertyChangedSignal("Text"):Connect(function()
		FilterToken += 1
		local token = FilterToken
		task.delay(CONFIG.FilterDebounceMs / 1000, function()
			if FilterToken == token then
				UI.ApplyFilter(FilterBox.Text)
			end
		end)
	end))

	UI.SelectTab("List")
	return true
end

-- Fallback: Edge's original GUI object, loaded only if native build fails.
local function mountFallbackGui()
	local ok, assets = pcall(function()
		return Game:GetObjects(CONFIG.LegacyGuiAsset)
	end)
	if not (ok and assets and assets[1]) then
		return false
	end
	local legacy = assets[1]
	local frame = legacy:FindFirstChild("PopupFrame")
	frame = (frame and frame:FindFirstChild("PopupFrame")) or frame or legacy
	frame.Parent = nil
	-- Rebuild our ScreenGui around the legacy frame so teardown still works.
	Gui = instance("ScreenGui", {
		Name = "PinkuAudioRipperLegacy",
		ResetOnSpawn = false,
		DisplayOrder = 999999,
	})
	frame.Parent = Gui
	ListFrame = frame:FindFirstChildWhichIsA("ScrollingFrame", true)
	RowTemplate = nil -- legacy template lives inside the loaded asset
	UI.Log("Native GUI build failed; loaded Edge's legacy GUI object (reduced feature set).")
	UI.Log("Scanning still works; rows added via legacy template clones when available.")
	return true
end

local function mountGui()
	Gui.Parent = nil
	local mounted = false
	pcall(function()
		if typeof(syn) == "table" and typeof(syn.protect_gui) == "function" then
			syn.protect_gui(Gui)
		end
	end)
	pcall(function()
		if typeof(gethui) == "function" then
			Gui.Parent = gethui()
			mounted = true
		end
	end)
	if not mounted then
		mounted = pcall(function()
			Gui.Parent = Game:GetService("CoreGui")
		end)
	end
	if not mounted then
		pcall(function()
			local pg = LocalPlayer and LocalPlayer:FindFirstChildOfClass("PlayerGui")
			if pg then
				Gui.Parent = pg
				mounted = true
			end
		end)
	end
	return mounted
end

-- ==========================================================================
-- COLLECTOR
-- ==========================================================================

local Collector = {}

Pinku.Entries = {}
Pinku.AutoScanEnabled = CONFIG.AutoScanDefault
local DedupeBySoundId = {} -- Edge's dedupe: keyed on the raw SoundId string
local IgnoreSet = {}
for _, sid in ipairs(IGNORE_LIST) do
	IgnoreSet[sid] = true
end
local WarnedCap = false
local Scanning = false

-- Cache so repeat IDs cost nothing (defect fix: shared `Asset` global + no cache).
local NameCache = {}
local NameQueue = {}
local NameInFlight = 0
local LastNameCallClock = 0

local function applyResolvedName(entry, resolvedName)
	if resolvedName and resolvedName ~= "" then
		entry.name = resolvedName
	end
	UI.UpdateEntryName(entry)
end

-- Throttled pump: max 3 GetProductInfo calls in flight, 200ms spacing,
-- retry twice with backoff, then fall back to the instance name.
local function pumpNameQueue()
	while #NameQueue > 0 and NameInFlight < CONFIG.ProductInfoMaxInFlight do
		local entry = table.remove(NameQueue, 1)
		local cached = NameCache[entry.id]
		if cached ~= nil then
			applyResolvedName(entry, cached)
		else
			NameInFlight += 1
			task.spawn(function()
				-- spacing between call STARTS
				local earliest = LastNameCallClock + CONFIG.ProductInfoSpacingMs / 1000
				local now = os.clock()
				if now < earliest then
					task.wait(earliest - now)
				end
				LastNameCallClock = os.clock()

				local resolved = false
				for attempt = 0, CONFIG.ProductInfoRetries do
					local ok, info = pcall(function()
						return MarketplaceService:GetProductInfo(entry.id)
					end)
					if ok and type(info) == "table" and info.Name and info.Name ~= "" then
						resolved = info.Name
						break
					end
					if attempt < CONFIG.ProductInfoRetries then
						task.wait(CONFIG.ProductInfoRetryBackoffMs / 1000 * (2 ^ attempt))
					end
				end
				NameCache[entry.id] = resolved
				NameInFlight -= 1
				applyResolvedName(entry, resolved)
				pumpNameQueue()
			end)
		end
	end
end

-- Returns { kind = "asset"|"hash"|"engine", id = number|string } or nil.
-- Edge's extraction order is preserved for engine and numeric paths, with one
-- ordering fix: hash prefixes must be tested BEFORE the %d+ fallback, which
-- would otherwise mangle "&0hash=abc777x" into a bogus numeric id (or reject
-- digit-free hashes outright).
local function classifySoundId(sid)
	sid = tostring(sid or "")

	-- hash entries first — they can't be resolved numerically and must never
	-- be fed through the numeric fallback
	for _, prefix in ipairs({ "&hash=", "&0hash=" }) do
		local hashRaw = string.match(sid, prefix .. ".+")
		if hashRaw then
			return { kind = "hash", id = string.sub(hashRaw, #prefix + 1) }
		end
	end

	local raw = string.match(sid, "rbxasset://sounds.+")
		or string.match(sid, "%d+")
	if not raw then
		return nil -- empty / non-numeric junk: reject
	end

	if string.sub(raw, 1, 11) == "rbxasset://" then
		-- engine asset path: listed, but never fetchable and never hits the API
		return { kind = "engine", id = raw }
	end

	-- rbxassetid://<id> / bare numeric / https://...asset/?id=<id> all reduce
	-- to digits via the %d+ fallback.
	local id = tonumber(string.match(raw, "%d+"))
	if not id or id == 0 or id <= 0 then
		return nil -- reject 0 and junk
	end
	return { kind = "asset", id = math.floor(id) }
end

-- ONE append path shared by the scan loop, the auto-scan listeners, and the
-- StringValue/attribute carriers (defect fix: duplicated block).
local function addRaw(soundId, fallbackName, path)
	soundId = tostring(soundId or "")
	if soundId == "" or IgnoreSet[soundId] or DedupeBySoundId[soundId] then
		return false
	end
	if #Pinku.Entries >= CONFIG.MaxEntries then
		if not WarnedCap then
			WarnedCap = true
			notify("Pinku Audio Ripper", "List cap reached (" .. CONFIG.MaxEntries .. "). Further sounds ignored.")
			UI.Log("Entry cap of " .. CONFIG.MaxEntries .. " reached; new sounds are being skipped.")
		end
		return false
	end

	local class = classifySoundId(soundId)
	if not class then
		DedupeBySoundId[soundId] = true -- junk stays deduped so we don't re-reject forever
		return false
	end
	DedupeBySoundId[soundId] = true

	local entry = {
		id = class.id,
		soundId = soundId,
		name = tostring(fallbackName or "unknown"),
		path = tostring(path or "unknown"),
		isHash = class.kind == "hash",
		selected = false,
		status = "pending", -- pending | ok | failed | hash-only | engine-asset
	}
	table.insert(Pinku.Entries, entry)
	if RowTemplate then
		UI.AddRow(entry)
	end
	UI.RefreshCount()

	-- Engine paths and hash strings never touch GetProductInfo (defect fix).
	if class.kind == "asset" then
		table.insert(NameQueue, entry)
		pumpNameQueue()
	end
	return true
end

function Collector.AddEntry(sound)
	local ok, path = pcall(function()
		return sound:GetFullName()
	end)
	addRaw(sound.SoundId, sound.Name, ok and path or sound.Name)
end

-- StringValues named "SoundId"/"AudioId", SoundGroup/attribute carriers.
function Collector.CollectFromInstance(inst)
	pcall(function()
		if inst:IsA("Sound") then
			Collector.AddEntry(inst)
		elseif inst:IsA("StringValue") and (inst.Name == "SoundId" or inst.Name == "AudioId") then
			local ok, path = pcall(function()
				return inst:GetFullName()
			end)
			addRaw(inst.Value, inst.Name, ok and path or inst.Name)
		elseif inst:IsA("SoundGroup") then
			-- SoundGroups carry no SoundId of their own; children are covered
			-- by DescendantAdded, but honor attribute-carried ids if present.
			for _, attrName in ipairs({ "SoundId", "AudioId" }) do
				local attr = inst:GetAttribute(attrName)
				if type(attr) == "string" and attr ~= "" then
					addRaw(attr, inst.Name .. " (" .. attrName .. ")", inst:GetFullName())
				end
			end
		else
			local attr = inst:GetAttribute("SoundId") or inst:GetAttribute("AudioId")
			if type(attr) == "string" and attr ~= "" then
				addRaw(attr, inst.Name .. " (attr)", inst:GetFullName())
			end
		end
	end)
end

local function scanLoop(container, label)
	if Scanning then
		notify("Pinku Audio Ripper", "Scan already running")
		return
	end
	Scanning = true
	UI.SetState("Scanning")
	task.spawn(function()
		UI.Log("Scanning " .. label .. "…")
		local ok, descendants = pcall(function()
			return container:GetDescendants()
		end)
		if ok and descendants then
			for i, inst in ipairs(descendants) do
				if not Pinku.Running then
					break
				end
				if i % 250 == 0 then
					task.wait() -- never block the main thread
				end
				Collector.CollectFromInstance(inst)
			end
		else
			UI.Log("Scan failed for " .. label .. ": " .. tostring(descendants))
		end
		Scanning = false
		UI.SetState("Idle")
		UI.Log("Scan of " .. label .. " finished (" .. #Pinku.Entries .. " total).")
	end)
end

function Pinku.ScanContainer(container, label)
	scanLoop(container, label)
end

-- Auto-scan listeners live for the whole session; gated on the toggle.
local function bindAutoScan()
	trackConnection(Game.DescendantAdded:Connect(function(inst)
		if not Pinku.AutoScanEnabled then
			return
		end
		task.spawn(Collector.CollectFromInstance, inst)
	end))
	-- Workspace listener reacts faster to streamed-in content; dedupe makes
	-- the double delivery harmless.
	trackConnection(Game:GetService("Workspace").DescendantAdded:Connect(function(inst)
		if not Pinku.AutoScanEnabled then
			return
		end
		task.spawn(Collector.CollectFromInstance, inst)
	end))
end

function Pinku.SetAutoScan(enabled)
	Pinku.AutoScanEnabled = enabled and true or false
	UI.SetAutoScanVisual(Pinku.AutoScanEnabled)
	notify("Pinku Audio Ripper", "Auto-Scan " .. (Pinku.AutoScanEnabled and "enabled" or "disabled"))
	UI.Log("Auto-Scan " .. (Pinku.AutoScanEnabled and "ON" or "OFF"))
end

function Pinku.ClearSelected()
	for i = #Pinku.Entries, 1, -1 do
		local entry = Pinku.Entries[i]
		if entry.selected then
			UI.RemoveRow(entry)
			table.remove(Pinku.Entries, i)
		end
	end
	UI.RefreshCount()
end

function Pinku.ClearAll()
	for _, entry in ipairs(Pinku.Entries) do
		UI.RemoveRow(entry)
	end
	table.clear(Pinku.Entries)
	table.clear(DedupeBySoundId)
	WarnedCap = false
	UI.RefreshCount()
end

-- ==========================================================================
-- DOWNLOADER
-- ==========================================================================

local Downloader = {}

local ExportState = {
	running = false,
	stop = false,
	total = 0,
	done = 0,
	failed = 0,
	results = {}, -- manifest records for this run
}

-- Leading magic bytes → container extension.
local function classifyAudio(body)
	if type(body) ~= "string" or #body < 4 then
		return "dat"
	end
	if string.sub(body, 1, 4) == "OggS" then
		return "ogg"
	end
	if string.sub(body, 1, 3) == "ID3" then
		return "mp3"
	end
	local b1, b2 = string.byte(body, 1, 2)
	if b1 == 0xFF and b2 == 0xFB then
		return "mp3" -- MPEG-1 Layer 3 frame sync
	end
	if string.sub(body, 1, 4) == "RIFF" then
		return "wav"
	end
	return "dat"
end

local function fetchWithBackoff(url)
	for attempt = 1, CONFIG.MaxDownloadAttempts do
		if ExportState.stop then
			return nil, "stopped"
		end
		local ok, resp = pcall(function()
			-- FollowRedirects is declared both ways: Synapse-style Options and
			-- top-level, so every dispatcher honors it (most follow by default).
			return HttpRequest({
				Url = url,
				Method = "GET",
				Headers = { ["Accept"] = "*/*" },
				FollowRedirects = true,
				Options = { FollowRedirects = true },
			})
		end)
		local code, body
		if ok and type(resp) == "table" then
			-- response field names differ across executors; cover the common set
			code = tonumber(resp.StatusCode or resp.status_code or resp.code or resp.status) or 0
			body = resp.Body or resp.body or resp.body_bytes or resp.content
		elseif ok and type(resp) == "string" then
			code, body = 200, resp
		end
		if ok and code == 200 and type(body) == "string" and #body > 0 then
			return body, "ok"
		end
		local retryable = (not ok) or code == 0 or code == 429 or code >= 500
		if not retryable then
			return nil, "http " .. tostring(code) -- 404 etc: permanent
		end
		if attempt < CONFIG.MaxDownloadAttempts then
			task.wait((CONFIG.RetryBackoffMs[attempt] or 4000) / 1000)
		end
	end
	return nil, "retries exhausted"
end

-- Iterative collision resolver with a hard cap (defect fix: no recursion).
local function writeUnique(dir, base, ext, data)
	local name = base .. "." .. ext
	for attempt = 1, CONFIG.FilenameCollisionCap do
		local exists = false
		if ReadFile then
			exists = pcall(ReadFile, dir .. "/" .. name)
		end
		if not exists then
			local ok, err = pcall(WriteFile, dir .. "/" .. name, data)
			if ok then
				return name, #data
			end
			return nil, tostring(err)
		end
		name = string.format("%s_%d.%s", base, attempt + 1, ext)
	end
	return nil, "collision cap reached"
end

local function buildUrls(list)
	local lines = {}
	for _, entry in ipairs(list) do
		if type(entry.id) == "number" then
			table.insert(lines, CONFIG.AssetUrl .. tostring(entry.id))
		elseif entry.isHash then
			table.insert(lines, "# hash-only (not fetchable by id): " .. entry.soundId)
		else
			table.insert(lines, "# engine asset: " .. entry.soundId)
		end
	end
	return table.concat(lines, "\n")
end

local function finalizeExport(placeDir)
	local count, failed = ExportState.done, ExportState.failed
	ExportState.running = false
	UI.ShowProgress(false)

	if placeDir then
		-- manifest.json — every processed entry, hash-only included.
		pcall(WriteFile, placeDir .. "/manifest.json", jsonEncode(ExportState.results, true))
		pcall(WriteFile, placeDir .. "/urls.txt", buildUrls(ExportState.manifestList or {}))
	end

	if ExportState.stop then
		UI.SetState("Idle")
		notify("Pinku Audio Ripper", "Export stopped — " .. count .. " processed")
		UI.Log("Export stopped by user (" .. count .. " processed, " .. failed .. " failed).")
	else
		local state = failed > 0 and ("Errors: " .. failed) or "Done"
		UI.SetState(state)
		notify("Pinku Audio Ripper", string.format("Saved %d files (%d failed)", count - failed, failed))
		UI.Log(string.format("Export finished: %d ok, %d failed of %d.", count - failed, failed, ExportState.total))
	end
end

local function processEntry(entry, placeDir)
	-- Hash entries can't be resolved numerically: manifest only.
	if entry.isHash then
		entry.status = "hash-only"
		table.insert(ExportState.results, {
			id = entry.id,
			soundId = entry.soundId,
			path = entry.path,
			filename = "",
			bytes = 0,
			status = "hash-only",
		})
	elseif type(entry.id) ~= "number" then
		entry.status = "engine-asset"
		table.insert(ExportState.results, {
			id = entry.id,
			soundId = entry.soundId,
			path = entry.path,
			filename = "",
			bytes = 0,
			status = "engine-asset",
		})
	else
		local url = CONFIG.AssetUrl .. tostring(entry.id)
		local body, reason = fetchWithBackoff(url)
		if not body then
			entry.status = "failed"
			ExportState.failed += 1
			table.insert(ExportState.results, {
				id = entry.id,
				soundId = entry.soundId,
				path = entry.path,
				filename = "",
				bytes = 0,
				status = "failed (" .. tostring(reason) .. ")",
			})
			UI.Log("FAILED id " .. entry.id .. ": " .. tostring(reason))
		else
			local ext = classifyAudio(body)
			local base = tostring(entry.id) .. "_" .. sanitizeFilename(entry.name)
			local filename, bytesOrErr = writeUnique(placeDir, base, ext, body)
			if filename then
				entry.status = "ok"
				table.insert(ExportState.results, {
					id = entry.id,
					soundId = entry.soundId,
					path = entry.path,
					filename = filename,
					bytes = bytesOrErr,
					status = "ok",
				})
			else
				entry.status = "failed"
				ExportState.failed += 1
				table.insert(ExportState.results, {
					id = entry.id,
					soundId = entry.soundId,
					path = entry.path,
					filename = "",
					bytes = 0,
					status = "write failed (" .. tostring(bytesOrErr) .. ")",
				})
				UI.Log("WRITE FAILED id " .. entry.id .. ": " .. tostring(bytesOrErr))
			end
		end
	end

	ExportState.done += 1
	UI.SetProgress(ExportState.done, ExportState.total, ExportState.failed)
end

function Pinku.Export(exportSelected)
	if ExportState.running then
		notify("Pinku Audio Ripper", "Export already running")
		return
	end

	local list = {}
	for _, entry in ipairs(Pinku.Entries) do
		if not exportSelected or entry.selected then
			table.insert(list, entry)
		end
	end
	if #list == 0 then
		notify("Pinku Audio Ripper", exportSelected and "Nothing selected to export" or "No sounds found yet")
		return
	end

	if not ExecutorMode then
		-- STUDIO MODE: no filesystem — produce the URL list + manifest text.
		UI.SetState("Exporting")
		task.spawn(function()
			local urls = buildUrls(list)
			local manifest = {}
			for _, entry in ipairs(list) do
				table.insert(manifest, {
					id = entry.id,
					soundId = entry.soundId,
					path = entry.path,
					filename = "",
					bytes = 0,
					status = entry.isHash and "hash-only" or (type(entry.id) ~= "number" and "engine-asset" or "url-only"),
				})
			end
			local text = jsonEncode(manifest, true)
			UI.Log("STUDIO MODE — no writefile/makefolder, so here is the manifest:")
			UI.Log(text)
			UI.Log("URLs: " .. urls)
			print("[Pinku Audio Ripper] urls.txt contents:\n" .. urls)
			print("[Pinku Audio Ripper] manifest.json contents:\n" .. text)
			copyToClipboard(urls, "URL list")
			UI.SetState("Done")
			notify("Pinku Audio Ripper", "Studio mode: URLs copied, manifest printed")
		end)
		return
	end

	-- EXECUTOR MODE: worker pool with a shared cursor. Luau coroutines are
	-- cooperatively scheduled, so cursor increments between yields are safe.
	ExportState.running = true
	ExportState.stop = false
	ExportState.total = #list
	ExportState.done = 0
	ExportState.failed = 0
	table.clear(ExportState.results)
	ExportState.manifestList = list
	UI.SetState("Exporting")
	UI.ShowProgress(true)
	UI.SetProgress(0, #list, 0)

	task.spawn(function()
		local rootOk = pcall(MakeFolder, CONFIG.OutputRoot)
		if not rootOk then
			UI.Log("Could not create folder " .. CONFIG.OutputRoot)
		end
		local placeDir = CONFIG.OutputRoot .. "/" .. tostring(Game.PlaceId)
		pcall(MakeFolder, placeDir)

		local nextIndex = 0
		local workerCount = math.max(1, math.min(CONFIG.DownloadConcurrency, #list))
		local activeWorkers = workerCount

		local function worker()
			while ExportState.running and not ExportState.stop do
				nextIndex += 1
				local entry = list[nextIndex]
				if not entry then
					break
				end
				pcall(processEntry, entry, placeDir)
			end
			activeWorkers -= 1
			if activeWorkers == 0 and ExportState.running then
				pcall(finalizeExport, placeDir)
			end
		end

		if #list == 0 then
			pcall(finalizeExport, placeDir)
			return
		end
		for _ = 1, workerCount do
			task.spawn(worker)
		end
	end)
end

function Pinku.StopExport()
	if ExportState.running then
		ExportState.stop = true
		notify("Pinku Audio Ripper", "Stopping export…")
	else
		notify("Pinku Audio Ripper", "No export running")
	end
end

function Pinku.CopyUrls()
	if #Pinku.Entries == 0 then
		notify("Pinku Audio Ripper", "No sounds found yet")
		return
	end
	copyToClipboard(buildUrls(Pinku.Entries), "URL list")
end

-- ==========================================================================
-- INIT
-- ==========================================================================

Pinku.Running = true

function Pinku.Shutdown()
	if not Pinku.Running then
		return
	end
	Pinku.Running = false
	ExportState.running = false
	ExportState.stop = true
	UI.StopSample() -- destroy SampleSound
	disconnectAll() -- every listener we own
	if Gui then
		pcall(function()
			Gui:Destroy()
		end)
		Gui = nil
	end
	notify("Pinku Audio Ripper", "Closed.")
	print("[Pinku Audio Ripper] Clean shutdown complete.")
end

local function startupBanner()
	print("==================================================")
	print("Pinku Audio Ripper v" .. CONFIG.Version)
	print(CONFIG.Lineage)
	print("Mode: " .. (ExecutorMode and "EXECUTOR — real file export available" or "STUDIO — URL list + manifest only"))
	print("==================================================")
end

task.spawn(function()
	startupBanner()

	local built = false
	-- PRIMARY: fully native GUI, no external asset dependency.
	built = pcall(buildGui)
	if not built or not Gui then
		UI.Log("Native GUI build failed; trying Edge's GetObjects loader as fallback.")
		Gui = nil
		built = mountFallbackGui()
	end
	if not built or not Gui then
		warn("[Pinku Audio Ripper] Could not build any GUI; aborting.")
		return
	end

	if not mountGui() then
		warn("[Pinku Audio Ripper] Could not parent GUI to CoreGui/gethui/PlayerGui.")
	end

	if RowTemplate == nil then
		-- Legacy fallback has no template of ours; synthesize a minimal one so
		-- addRaw's row path stays functional.
		if ListFrame then
			RowTemplate = instance("Frame", {
				Size = UDim2.new(1, -8, 0, CONFIG.RowHeight),
				BackgroundColor3 = Color3.fromRGB(32, 32, 42),
				BorderSizePixel = 0,
				Visible = false,
			})
			RowTemplate.Parent = nil
			instance("StringValue", { Name = "ID", Value = "" }, RowTemplate)
			instance("StringValue", { Name = "NAME", Value = "" }, RowTemplate)
			instance("TextLabel", {
				Name = "NameLabel",
				Size = UDim2.new(1, -72, 1, 0),
				Position = UDim2.fromOffset(4, 0),
				BackgroundTransparency = 1,
				TextColor3 = CONFIG.Text,
				Font = Enum.Font.Gotham,
				TextSize = 11,
				TextXAlignment = Enum.TextXAlignment.Left,
				TextTruncate = Enum.TextTruncate.AtEnd,
			}, RowTemplate)
			local infoBtn = instance("TextButton", {
				Name = "InfoButton",
				Size = UDim2.fromOffset(40, 16),
				Position = UDim2.new(1, -44, 0, 3),
				BackgroundColor3 = CONFIG.Control,
				BorderSizePixel = 0,
				Text = "Info",
				TextColor3 = CONFIG.Text,
				Font = Enum.Font.Gotham,
				TextSize = 11,
			}, RowTemplate)
			trackConnection(infoBtn.MouseButton1Click:Connect(function()
				notify("Pinku Audio Ripper", "Info panel requires the native GUI")
			end))
			local check = instance("ImageButton", {
				Name = "CheckButton",
				Size = UDim2.fromOffset(18, 18),
				Position = UDim2.fromOffset(2, 2),
				BackgroundColor3 = CONFIG.Accent,
				BackgroundTransparency = 1,
				BorderSizePixel = 0,
				Image = "",
			}, RowTemplate)
			trackConnection(check.MouseButton1Click:Connect(function()
				for _, entry in ipairs(Pinku.Entries) do
					if entry.row == RowTemplate then
						entry.selected = not entry.selected
						check.BackgroundTransparency = entry.selected and 0 or 1
						break
					end
				end
			end))
		end
	end

	bindAutoScan()
	UI.SetAutoScanVisual(Pinku.AutoScanEnabled)
	UI.RefreshCount()

	-- auto-scan toasts are fired from SetAutoScan; startup guidance toasts:
	if ExecutorMode then
		notify("Pinku Audio Ripper", "Executor mode: files will export to workspace folder")
	else
		notify("Pinku Audio Ripper", "Studio mode: no writefile — URLs + manifest only")
	end
	notify("Pinku Audio Ripper", "Ready — click Scan All to begin")

	UI.Log("Pinku Audio Ripper started.")
	UI.Log(CONFIG.Lineage)
	UI.Log(ExecutorMode and "EXECUTOR MODE — binary export enabled." or "STUDIO MODE — file writes unavailable.")

	-- Studio users must enable HTTP requests if they later move to executor
	-- semantics; Studio itself can never write files, so we just surface it.
	if RunService:IsStudio() then
		UI.Log("Studio detected: enable 'Allow HTTP Requests' in Game Settings if you plan to test exports on a server.")
	end
end)

return Pinku
