-- GUI Saver: copies every ScreenGui (from anywhere: StarterGui, PlayerGui, any folder...)
-- into one StarterGui inside an .rbxlx file. Nothing else is saved (no parts, no map).
--
-- Optional settings, set BEFORE running the script:
--   getgenv().GuiSaverOptions = { Classes = { "LayerCollector" }, Decompile = false }

local OPTIONS = {
	Classes = { "ScreenGui" }, -- matched with IsA; { "LayerCollector" } = every gui type
	Dedupe = true, -- skip a PlayerGui copy if StarterGui already has the same class+name
	Decompile = true, -- decompile LocalScripts / ModuleScripts inside the guis
	DecompileTimeout = 10, -- seconds per script (-1 = no timeout)
	IncludeNil = false, -- also look at instances that have no parent
	FilePath = false, -- custom file name (default: "gui <PlaceId> <name>.rbxlx")
}

do
	local user = getgenv and getgenv().GuiSaverOptions
	if type(user) == "table" then
		for k, v in user do
			OPTIONS[k] = v
		end
	end
end

local CACHE_DIR = "ussi_cache/"
local CACHE_FILE = CACHE_DIR .. "GUI_API.json"
local API_URL = "https://raw.githubusercontent.com/MaximumADHD/Roblox-Client-Tracker/roblox/Mini-API-Dump.json"

local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local StarterGui = game:GetService("StarterGui")
local CollectionService = game:GetService("CollectionService")

local function index(o, k)
	return o[k]
end

local function log(...)
	print("[GUI Saver]", ...)
end

local lastYield = os.clock()
local function maybeYield() -- keeps the executor watchdog happy on big games
	if os.clock() - lastYield > 5 then
		pcall(task.wait)
		lastYield = os.clock()
	end
end

local FULL_VERSION = "UNKNOWN"
do
	local ok, v = pcall(function()
		return version()
	end)
	if ok and type(v) == "string" then
		FULL_VERSION = v
	else
		ok, v = pcall(function()
			return game:GetService("RunService"):GetRobloxVersion()
		end)
		if ok and type(v) == "string" then
			FULL_VERSION = v
		end
	end
end

----------------------------------------------------------------------------------------------------
-- API dump (small cached file, only what we need)
----------------------------------------------------------------------------------------------------

local function compact(classes)
	local out = {}
	for _, c in classes do
		local props = {}
		for _, m in c.Members do
			local ser = m.Serialization
			if m.MemberType == "Property" and ser and ser.CanLoad and ser.CanSave and m.ValueType then
				local scriptable = true
				if m.Tags then
					for _, t in m.Tags do
						if t == "NotScriptable" then
							scriptable = false
						end
					end
				end
				props[#props + 1] = { m.Name, m.ValueType.Name, m.ValueType.Category, scriptable }
			end
		end
		local notCreatable, isService = false, false
		if c.Tags then
			for _, t in c.Tags do
				if t == "NotCreatable" then
					notCreatable = true
				elseif t == "Service" then
					isService = true
				end
			end
		end
		out[c.Name] = { s = c.Superclass, p = props, nc = notCreatable, sv = isService }
	end
	return out
end

local function loadAPI()
	pcall(makefolder, CACHE_DIR)

	local cached
	if readfile then
		local ok, raw = pcall(readfile, CACHE_FILE)
		if ok and raw and raw ~= "" then
			local ok2, data = pcall(HttpService.JSONDecode, HttpService, raw)
			if ok2 and type(data) == "table" and type(data.classes) == "table" then
				cached = data
			end
		end
	end
	if cached and cached.version == FULL_VERSION then
		return cached.classes
	end

	local ok, raw = pcall(game.HttpGet, game, API_URL, true)
	if ok and raw and raw ~= "" then
		local ok2, data = pcall(HttpService.JSONDecode, HttpService, raw)
		if ok2 and type(data) == "table" and data.Classes then
			local classes = compact(data.Classes)
			if writefile then
				pcall(function()
					writefile(CACHE_FILE, HttpService:JSONEncode({ version = FULL_VERSION, classes = classes }))
				end)
			end
			return classes
		end
	end
	return cached and cached.classes -- stale cache is better than nothing
end

local API

-- Properties that must never be written
local BLACK = {
	BillboardGui = { PlayerToHideFrom = true },
	LuaSourceContainer = { ScriptGuid = true },
	Instance = {
		UniqueId = true,
		HistoryId = true,
		SourceAssetId = true,
		SourceContent = true,
		Tags = true, -- written separately
		AttributesSerialize = true, -- written separately
	},
}
-- NotScriptable properties that can be read through another name
local FIX = { GuiObject = { Sink = "InputSink" } }

local reflectionFilter
local contentSets = {}
local function contentAllowed(layerName)
	local set = contentSets[layerName]
	if set ~= nil then
		return set
	end
	set = false
	if reflectionFilter == nil then
		reflectionFilter = false
		pcall(function()
			reflectionFilter = {
				Security = SecurityCapabilities.new(unpack(Enum.SecurityCapability:GetEnumItems())),
				ExcludeDisplay = true,
				ExcludeInherited = true,
			}
		end)
	end
	if reflectionFilter then
		local ok, props = pcall(function()
			return game:GetService("ReflectionService"):GetPropertiesOfClass(layerName, reflectionFilter)
		end)
		if ok and props then
			set = {}
			for _, pr in props do
				if pr.Serialized then
					set[pr.Name] = true
				end
			end
		end
	end
	contentSets[layerName] = set
	return set
end

local propCache = {}
local function getProps(className)
	local cached = propCache[className]
	if cached then
		return cached
	end
	local list, seen = {}, {}
	local layerName = className
	while layerName do
		local layer = API[layerName]
		if not layer then
			break
		end
		local black, fix = BLACK[layerName], FIX[layerName]
		for _, p in layer.p do
			local name, vt, cat, scriptable = p[1], p[2], p[3], p[4]
			if not seen[name] and not (black and black[name]) then
				local read = scriptable and name or (fix and fix[name])
				if read then
					local keep = true
					if vt == "Content" or vt == "AssetContentMap" then
						local set = contentAllowed(layerName)
						keep = set and set[name] or false -- unknown = skip (avoids Content/ContentId duplicates)
					end
					if keep then
						seen[name] = true
						list[#list + 1] = { name = name, vt = vt, cat = cat, read = read }
					end
				end
			end
		end
		layerName = layer.s
	end
	propCache[className] = list
	return list
end

----------------------------------------------------------------------------------------------------
-- Encoding helpers
----------------------------------------------------------------------------------------------------

local ESC_PATTERN = "[&<>\"'\0\1-\9\11-\12\14-\31\127-\255]"
local ESC = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&#34;", ["'"] = "&#39;", ["\0"] = "" }
for a, b in string.gmatch(ESC_PATTERN, "(.)%-(.)") do
	for code = string.byte(a), string.byte(b) do
		ESC[string.char(code)] = "&#" .. code .. ";"
	end
end

local function str(raw)
	if raw == nil or raw == "" then
		return ""
	end
	if string.find(raw, "]]>", 1, true) then
		return (string.gsub(raw, ESC_PATTERN, ESC))
	end
	return "<![CDATA[" .. (string.gsub(raw, "\0", "")) .. "]]>"
end

local function num(n)
	if n ~= n then
		return "NAN"
	elseif n == math.huge then
		return "INF"
	elseif n == -math.huge then
		return "-INF"
	end
	return tostring(n)
end

local function int(n)
	return string.format("%d", n)
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64(s)
	local out, n = {}, 0
	for i = 1, #s, 3 do
		local a, b, c = string.byte(s, i, i + 2)
		local v = a * 65536 + (b or 0) * 256 + (c or 0)
		local i1, i2, i3, i4 = bit32.extract(v, 18, 6), bit32.extract(v, 12, 6), bit32.extract(v, 6, 6), bit32.extract(v, 0, 6)
		n += 1
		out[n] = string.sub(B64, i1 + 1, i1 + 1)
			.. string.sub(B64, i2 + 1, i2 + 1)
			.. (b and string.sub(B64, i3 + 1, i3 + 1) or "=")
			.. (c and string.sub(B64, i4 + 1, i4 + 1) or "=")
	end
	return table.concat(out)
end

local function vec(x, y, z)
	return "<X>" .. num(x) .. "</X><Y>" .. num(y) .. "</Y>" .. (z and ("<Z>" .. num(z) .. "</Z>") or "")
end

local function range(v)
	return (v ~= v) and "0" or num(v)
end

local ENC = {
	bool = function(v)
		return "bool", v and "true" or "false"
	end,
	string = function(v)
		return "string", str(v)
	end,
	ProtectedString = function(v)
		return "ProtectedString", str(v)
	end,
	int = function(v)
		return "int", int(v)
	end,
	int64 = function(v)
		return "int64", int(v)
	end,
	float = function(v)
		return "float", num(v)
	end,
	double = function(v)
		return "double", num(v)
	end,
	UDim = function(v)
		return "UDim", "<S>" .. num(v.Scale) .. "</S><O>" .. int(v.Offset) .. "</O>"
	end,
	UDim2 = function(v)
		local x, y = v.X, v.Y
		return "UDim2",
			"<XS>" .. num(x.Scale) .. "</XS><XO>" .. int(x.Offset) .. "</XO><YS>" .. num(y.Scale) .. "</YS><YO>" .. int(
				y.Offset
			) .. "</YO>"
	end,
	Rect = function(v)
		return "Rect2D", "<min>" .. vec(v.Min.X, v.Min.Y) .. "</min><max>" .. vec(v.Max.X, v.Max.Y) .. "</max>"
	end,
	Color3 = function(v)
		return "Color3", "<R>" .. num(v.R) .. "</R><G>" .. num(v.G) .. "</G><B>" .. num(v.B) .. "</B>"
	end,
	Vector2 = function(v)
		return "Vector2", vec(v.X, v.Y)
	end,
	Vector3 = function(v)
		return "Vector3", vec(v.X, v.Y, v.Z)
	end,
	Vector2int16 = function(v)
		return "Vector2int16", vec(v.X, v.Y)
	end,
	Vector3int16 = function(v)
		return "Vector3int16", vec(v.X, v.Y, v.Z)
	end,
	BrickColor = function(v)
		return "BrickColor", int(v.Number)
	end,
	NumberRange = function(v)
		return "NumberRange", range(v.Min) .. " " .. range(v.Max)
	end,
	NumberSequence = function(v)
		local t = {}
		for _, k in v.Keypoints do
			t[#t + 1] = range(k.Time) .. " " .. range(k.Value) .. " " .. range(k.Envelope) .. " "
		end
		return "NumberSequence", table.concat(t)
	end,
	ColorSequence = function(v)
		local t = {}
		for _, k in v.Keypoints do
			local c = k.Value
			t[#t + 1] = range(k.Time) .. " " .. range(c.R) .. " " .. range(c.G) .. " " .. range(c.B) .. " 0 "
		end
		return "ColorSequence", table.concat(t)
	end,
	Font = function(v)
		local okW, weight = pcall(index, v, "Weight")
		local okS, style = pcall(index, v, "Style")
		local family = v.Family
		return "Font",
			"<Family>"
				.. (family == "" and "<null></null>" or ("<url>" .. str(family) .. "</url>"))
				.. "</Family><Weight>"
				.. (okW and int(weight.Value) or "")
				.. "</Weight><Style>"
				.. (okS and style.Name or "")
				.. "</Style>"
	end,
	Content = function(v)
		if v.SourceType == Enum.ContentSourceType.Uri then
			return "Content", "<uri>" .. str(v.Uri) .. "</uri>"
		end
		return "Content", "<null></null>"
	end,
	ContentId = function(v)
		return "Content", v == "" and "<null></null>" or ("<url>" .. str(v) .. "</url>")
	end,
	CFrame = function(v)
		local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = v:GetComponents()
		return "CoordinateFrame",
			vec(x, y, z)
				.. "<R00>" .. num(r00) .. "</R00><R01>" .. num(r01) .. "</R01><R02>" .. num(r02) .. "</R02>"
				.. "<R10>" .. num(r10) .. "</R10><R11>" .. num(r11) .. "</R11><R12>" .. num(r12) .. "</R12>"
				.. "<R20>" .. num(r20) .. "</R20><R21>" .. num(r21) .. "</R21><R22>" .. num(r22) .. "</R22>"
	end,
}

-- Attributes: same binary blob Roblox uses (subset of types, the common ones)
local scratch = buffer.create(8)
local function u32(n)
	buffer.writeu32(scratch, 0, n)
	return buffer.readstring(scratch, 0, 4)
end
local function i32(n)
	buffer.writei32(scratch, 0, n)
	return buffer.readstring(scratch, 0, 4)
end
local function f32(n)
	buffer.writef32(scratch, 0, n)
	return buffer.readstring(scratch, 0, 4)
end
local function f64(n)
	buffer.writef64(scratch, 0, n)
	return buffer.readstring(scratch, 0, 8)
end

local ATTR = {
	string = { 0x02, function(v) return u32(#v) .. v end },
	boolean = { 0x03, function(v) return v and "\1" or "\0" end },
	number = { 0x06, f64 },
	UDim = { 0x09, function(v) return f32(v.Scale) .. i32(v.Offset) end },
	UDim2 = { 0x0A, function(v) return f32(v.X.Scale) .. i32(v.X.Offset) .. f32(v.Y.Scale) .. i32(v.Y.Offset) end },
	BrickColor = { 0x0E, function(v) return u32(v.Number) end },
	Color3 = { 0x0F, function(v) return f32(v.R) .. f32(v.G) .. f32(v.B) end },
	Vector2 = { 0x10, function(v) return f32(v.X) .. f32(v.Y) end },
	Vector3 = { 0x11, function(v) return f32(v.X) .. f32(v.Y) .. f32(v.Z) end },
	NumberRange = { 0x1B, function(v) return f32(v.Min) .. f32(v.Max) end },
	Rect = { 0x1C, function(v) return f32(v.Min.X) .. f32(v.Min.Y) .. f32(v.Max.X) .. f32(v.Max.Y) end },
}

local function attributeBlob(attrs)
	local names = {}
	for name in attrs do
		if ATTR[typeof(attrs[name])] then
			names[#names + 1] = name
		end
	end
	if #names == 0 then
		return nil
	end
	table.sort(names)
	local parts = { u32(#names) }
	for _, name in names do
		local v = attrs[name]
		local def = ATTR[typeof(v)]
		parts[#parts + 1] = u32(#name) .. name .. string.char(def[1]) .. def[2](v)
	end
	return table.concat(parts)
end

----------------------------------------------------------------------------------------------------
-- Decompile (one at a time, with timeout)
----------------------------------------------------------------------------------------------------

local function makeTimed(timeout, f)
	if timeout < 0 then
		return function(...)
			return pcall(f, ...)
		end
	end
	local busy = false -- a timed-out call may still be running: never run two at once
	return function(...)
		if busy then
			local t = os.clock()
			while busy and os.clock() - t < timeout do
				task.wait()
			end
			if busy then
				return false, "Decompiler is stuck on a previous script"
			end
		end
		local thread, args = coroutine.running(), table.pack(...)
		local done, waiting, r1, r2 = false, false, nil, nil
		local function finish(ok, res)
			if done then
				return
			end
			done, r1, r2 = true, ok, res
			if waiting then
				task.spawn(thread)
			end
		end
		busy = true
		task.spawn(function()
			local ok, res = pcall(f, table.unpack(args, 1, args.n))
			busy = false
			finish(ok, res)
		end)
		local timer = task.delay(timeout, finish, false, "Decompiler timed out")
		if not done then
			waiting = true
			coroutine.yield()
		end
		pcall(task.cancel, timer)
		return r1, r2
	end
end

local timedDecompile = decompile and makeTimed(OPTIONS.DecompileTimeout, decompile)

local function sourceOf(scr)
	if not OPTIONS.Decompile then
		return "-- Decompiling is disabled"
	end
	local isLocal = scr:IsA("LocalScript")
	if
		isLocal and scr.RunContext == Enum.RunContext.Server
		or not isLocal and scr:IsA("Script") and scr.RunContext ~= Enum.RunContext.Client
	then
		return "-- [FilteringEnabled] Server Scripts are IMPOSSIBLE to save"
	end
	if not timedDecompile then
		return "-- Your Executor does NOT have a Decompiler"
	end
	local ok, res = timedDecompile(scr)
	local body
	if ok and res then
		body = string.gsub(res, "\0", "\\0")
	else
		body = "--[[ Failed to decompile. Reason:\n" .. tostring(res or "Empty Output") .. "\n]]"
	end
	return "-- Saved by GUI Saver\n\n" .. body
end

----------------------------------------------------------------------------------------------------
-- Collect guis
----------------------------------------------------------------------------------------------------

local function collectGuis()
	local classes = OPTIONS.Classes
	if type(classes) == "string" then
		classes = { classes }
	end
	local function isGui(inst)
		for _, c in classes do
			if inst:IsA(c) then
				return true
			end
		end
		return false
	end

	local guis, seen, starterKeys = {}, {}, {}
	local function scan(root, origin)
		local stack, size = { root }, 1
		while size > 0 do
			local inst = stack[size]
			stack[size] = nil
			size -= 1
			maybeYield()

			local okIs, isIt = pcall(isGui, inst)
			if okIs and isIt then
				if not seen[inst] then
					seen[inst] = true
					local key = inst.ClassName .. "\0" .. inst.Name
					if origin == "starter" then
						starterKeys[key] = true
					end
					if not (origin == "players" and OPTIONS.Dedupe and starterKeys[key]) then
						guis[#guis + 1] = inst
					end
				end
			else
				local ok, kids = pcall(inst.GetChildren, inst)
				if ok then
					for _, child in kids do
						size += 1
						stack[size] = child
					end
				end
			end
		end
	end

	-- StarterGui first so Dedupe can compare PlayerGui copies against it
	scan(StarterGui, "starter")
	scan(Players, "players")
	for _, child in game:GetChildren() do
		local cn = child.ClassName
		if child ~= StarterGui and child ~= Players and cn ~= "CoreGui" and cn ~= "CorePackages" then
			scan(child, "other")
		end
	end
	if OPTIONS.IncludeNil and getnilinstances then
		for _, inst in getnilinstances() do
			if not inst:IsA("ServiceProvider") then
				scan(inst, "nil")
			end
		end
	end
	return guis
end

----------------------------------------------------------------------------------------------------
-- Build tree + write XML
----------------------------------------------------------------------------------------------------

local refs, nodeCount = {}, 0

local function build(inst, depth)
	nodeCount += 1
	local id = "RBX" .. nodeCount
	refs[inst] = id
	maybeYield()

	local cn = inst.ClassName
	local info = API[cn]
	local node = { inst = inst, ref = id, tag = cn, children = {} }
	if not info or info.nc or info.sv then
		node.tag = "Folder"
		node.name = "[" .. cn .. "] " .. inst.Name
	end

	if depth < 300 then
		local ok, kids = pcall(inst.GetChildren, inst)
		if ok then
			for _, child in kids do
				if not refs[child] then
					node.children[#node.children + 1] = build(child, depth + 1)
				end
			end
		end
	end
	return node
end

local defaults = {}
local function defaultOf(class, rec)
	local d = defaults[class]
	if d == nil then
		local ok, inst = pcall(Instance.new, class)
		d = ok and inst or false
		defaults[class] = d
	end
	if d then
		local ok, v = pcall(index, d, rec.read)
		if ok then
			return v
		end
	end
end

local function encode(rec, v)
	if rec.cat == "Enum" then
		if typeof(v) == "EnumItem" then
			return "token", int(v.Value)
		end
		return nil
	elseif rec.cat == "Class" then
		local id = v and refs[v]
		if id then
			return "Ref", id
		end
		return nil
	end
	local enc = ENC[rec.vt]
	if enc then
		return enc(v)
	end
end

local function prop(out, tag, name, text)
	out[#out + 1] = "<" .. tag .. ' name="' .. name .. '">' .. text .. "</" .. tag .. ">"
end

local function writeNode(node, out)
	local inst = node.inst
	out[#out + 1] = '<Item class="' .. node.tag .. '" referent="' .. node.ref .. '"><Properties>'

	local isScript = node.tag ~= "Folder" and inst:IsA("LuaSourceContainer")
	local propClass = node.tag == "Folder" and "Instance" or node.tag
	for _, rec in getProps(propClass) do
		if rec.dead then
			continue
		end
		local value
		if isScript and rec.name == "Source" then
			value = sourceOf(inst)
		elseif rec.name == "Name" and node.name then
			value = node.name
		else
			local ok, v = pcall(index, inst, rec.read)
			if not ok then
				rec.dead = true
				continue
			end
			value = v
		end

		if value == nil then
			continue
		end
		if rec.vt ~= "ProtectedString" and rec.cat ~= "Class" and not (rec.name == "Name" and node.name) then
			local d = defaultOf(node.tag, rec)
			if d ~= nil and d == value then
				continue
			end
		end

		local ok, tag, text = pcall(encode, rec, value)
		if ok and tag then
			prop(out, tag, rec.name, text)
		end
	end

	local okT, tags = pcall(CollectionService.GetTags, CollectionService, inst)
	if okT and #tags > 0 then
		prop(out, "BinaryString", "Tags", b64(table.concat(tags, "\0")))
	end
	local okA, attrs = pcall(inst.GetAttributes, inst)
	if okA and next(attrs) then
		local okB, blob = pcall(attributeBlob, attrs)
		if okB and blob then
			prop(out, "BinaryString", "AttributesSerialize", b64(blob))
		end
	end

	out[#out + 1] = "</Properties>"
	for _, child in node.children do
		writeNode(child, out)
	end
	out[#out + 1] = "</Item>"
end

----------------------------------------------------------------------------------------------------
-- Main
----------------------------------------------------------------------------------------------------

local function cleanName(s)
	return string.sub(string.gsub(string.gsub(s, "[^%w _]", ""), " +", " "), 1, 120)
end

local function main()
	assert(writefile, "writefile is not available in this executor")

	API = loadAPI()
	assert(API, "Could not load the API dump (no internet and no cache)")

	local guis = collectGuis()
	log("found " .. #guis .. " interface(s)")

	local nodes = {}
	for i, gui in guis do
		nodes[i] = build(gui, 1)
	end

	local out = {
		'<roblox version="4">',
		'<Item class="StarterGui" referent="RBX0"><Properties><string name="Name">StarterGui</string></Properties>',
	}
	for _, node in nodes do
		writeNode(node, out)
	end
	out[#out + 1] = "</Item></roblox>"

	for _, d in defaults do
		if d then
			pcall(d.Destroy, d)
		end
	end

	local path = OPTIONS.FilePath
	if not path then
		local placeName
		pcall(function()
			placeName = game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId).Name
		end)
		local base = cleanName("gui " .. game.PlaceId .. (placeName and (" " .. placeName) or ""))
		path = base .. ".rbxlx"
		if isfile then
			local n = 0
			while isfile(path) do
				n += 1
				path = base .. "(" .. n .. ").rbxlx"
			end
		end
	end

	writefile(path, table.concat(out))
	log("saved " .. nodeCount .. " instances to " .. path)
	pcall(function()
		StarterGui:SetCore("SendNotification", {
			Title = "GUI Saver",
			Text = "Saved " .. #guis .. " gui(s) to " .. path,
			Duration = 10,
		})
	end)
	return path
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
	warn("[GUI Saver] Failed:\n" .. tostring(err))
end
return ok and err or nil
