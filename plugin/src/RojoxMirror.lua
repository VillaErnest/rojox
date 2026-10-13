local ChangeHistoryService = game:GetService("ChangeHistoryService")
local HttpService = game:GetService("HttpService")

local Rojo = script:FindFirstAncestor("Rojo")
local Packages = Rojo.Packages

local Log = require(Packages.Log)
local RbxDom = require(Packages.RbxDom)
local database = require(Packages.RbxDom.database)

local DEBOUNCE_SECONDS = 3
local POLL_SECONDS = 1
local YIELD_EVERY = 400

local RojoxMirror = {}
RojoxMirror.__index = RojoxMirror

local propertyCache: { [string]: { { name: string, descriptor: any } } } = {}

local function serializableProperties(className: string)
	local cached = propertyCache[className]
	if cached then
		return cached
	end
	local found = {}
	local seen = {}
	local currentName = className
	while currentName ~= nil do
		local class = database.Classes[currentName]
		if class == nil then
			break
		end
		for name, data in class.Properties do
			local canonical = data.Kind.Canonical
			if
				seen[name] == nil
				and name ~= "Name"
				and canonical ~= nil
				and canonical.Serialization ~= "DoesNotSerialize"
				and data.Scriptability ~= "None"
			then
				seen[name] = true
				local descriptor = RbxDom.findCanonicalPropertyDescriptor(className, name)
				if descriptor ~= nil then
					table.insert(found, { name = name, descriptor = descriptor })
				end
			end
		end
		currentName = class.Superclass
	end
	table.sort(found, function(a, b)
		return a.name < b.name
	end)
	propertyCache[className] = found
	return found
end

local function isFinite(value: any): boolean
	if type(value) == "number" then
		return value == value and value ~= math.huge and value ~= -math.huge
	end
	if type(value) == "table" then
		for _, inner in value do
			if not isFinite(inner) then
				return false
			end
		end
	end
	return true
end

local function encodeTree(root: Instance)
	local ids = {}
	local count = 0
	local visited = 0
	local function idOf(instance: Instance): string
		local id = ids[instance]
		if id == nil then
			count += 1
			id = string.format("%032x", count)
			ids[instance] = id
		end
		return id
	end
	local function encode(instance: Instance)
		visited += 1
		if visited % YIELD_EVERY == 0 then
			task.wait()
		end
		local properties = {}
		local any = false
		for _, entry in serializableProperties(instance.ClassName) do
			local ok, value = entry.descriptor:read(instance)
			if not ok then
				continue
			end
			if entry.descriptor.dataType == "Ref" then
				if typeof(value) == "Instance" and (value == root or value:IsDescendantOf(root)) then
					properties[entry.name] = { Ref = idOf(value) }
					any = true
				end
				continue
			end
			local encodeOk, encoded = RbxDom.EncodedValue.encode(value, entry.descriptor.dataType)
			if encodeOk and isFinite(encoded) then
				properties[entry.name] = encoded
				any = true
			end
		end
		local children = {}
		for _, child in instance:GetChildren() do
			if child.Archivable then
				table.insert(children, encode(child))
			end
		end
		return {
			id = idOf(instance),
			className = instance.ClassName,
			name = instance.Name,
			properties = if any then properties else nil,
			children = children,
		}
	end
	return encode(root)
end

local function resolve(path: string): Instance?
	local current: Instance? = game
	for _, segment in string.split(path, ".") do
		current = current and current:FindFirstChild(segment)
	end
	return current
end

local function childKeys(root: Instance): { [string]: Instance }
	local keys = {}
	local used = {}
	for _, child in root:GetChildren() do
		if not child.Archivable then
			continue
		end
		local base = child.Name
		local count = (used[base] or 0) + 1
		used[base] = count
		keys[if count == 1 then base else string.format("%s (%d)", base, count)] = child
	end
	return keys
end

function RojoxMirror.new(apiContext, roots: { string })
	return setmetatable({
		__apiContext = apiContext,
		__roots = roots,
		__running = false,
		__dirtyAt = nil,
		__allDirty = true,
		__dirty = {},
		__last = {},
		__connections = {},
		__watched = {},
		__flushing = false,
	}, RojoxMirror)
end

function RojoxMirror:markAll()
	self.__allDirty = true
	self.__dirtyAt = os.clock()
end

function RojoxMirror:__markFrom(rootPath: string, root: Instance, instance: Instance)
	local current = instance
	while current ~= nil and current.Parent ~= root do
		current = current.Parent
	end
	if current ~= nil then
		self.__dirty[rootPath] = self.__dirty[rootPath] or {}
		self.__dirty[rootPath][current] = true
	else
		self.__allDirty = true
	end
	self.__dirtyAt = os.clock()
end

function RojoxMirror:__watch(rootPath: string, root: Instance)
	if self.__watched[rootPath] == root then
		return
	end
	self.__watched[rootPath] = root
	table.insert(
		self.__connections,
		root.DescendantAdded:Connect(function(instance)
			self:__markFrom(rootPath, root, instance)
		end)
	)
	table.insert(
		self.__connections,
		root.DescendantRemoving:Connect(function(instance)
			if instance.Parent == root then
				self.__allDirty = true
				self.__dirtyAt = os.clock()
			else
				self:__markFrom(rootPath, root, instance)
			end
		end)
	)
end

function RojoxMirror:start()
	if self.__running then
		return
	end
	self.__running = true
	for _, signal in
		{
			ChangeHistoryService.OnRecordingFinished,
			ChangeHistoryService.OnUndo,
			ChangeHistoryService.OnRedo,
		}
	do
		table.insert(
			self.__connections,
			signal:Connect(function()
				self:markAll()
			end)
		)
	end
	self:markAll()
	task.spawn(function()
		while self.__running do
			task.wait(POLL_SECONDS)
			if self.__dirtyAt ~= nil and os.clock() - self.__dirtyAt >= DEBOUNCE_SECONDS then
				self:flush()
			end
		end
	end)
end

function RojoxMirror:stop()
	self.__running = false
	for _, connection in self.__connections do
		connection:Disconnect()
	end
	self.__connections = {}
	self.__watched = {}
end

function RojoxMirror:flush()
	if self.__flushing then
		return
	end
	self.__flushing = true
	self.__dirtyAt = nil
	local allDirty = self.__allDirty
	local dirty = self.__dirty
	self.__allDirty = false
	self.__dirty = {}
	local sent, removed = 0, 0

	for _, rootPath in self.__roots do
		local root = resolve(rootPath)
		if root == nil then
			continue
		end
		self:__watch(rootPath, root)
		local last = self.__last[rootPath] or {}
		self.__last[rootPath] = last
		local keys = childKeys(root)
		local dirtyHere = dirty[rootPath] or {}
		for key, child in keys do
			if not allDirty and not dirtyHere[child] and last[key] ~= nil then
				continue
			end
			local ok, tree = pcall(encodeTree, child)
			if not ok then
				Log.warn("[Rojox mirror] could not encode {}: {}", child:GetFullName(), tree)
				continue
			end
			local encoded, fingerprint = pcall(HttpService.JSONEncode, HttpService, tree)
			if not encoded then
				Log.warn("[Rojox mirror] could not fingerprint {}: {}", child:GetFullName(), fingerprint)
				continue
			end
			if last[key] == fingerprint then
				continue
			end
			local success = self.__apiContext:mirror(rootPath, key, tree):await()
			if success then
				last[key] = fingerprint
				sent += 1
			end
		end
		for key in last do
			if keys[key] == nil then
				local success = self.__apiContext:mirror(rootPath, key, nil):await()
				if success then
					last[key] = nil
					removed += 1
				end
			end
		end
	end

	if sent > 0 or removed > 0 then
		Log.info("[Rojox mirror] wrote {} and removed {} file(s)", sent, removed)
	end
	self.__flushing = false
end

return RojoxMirror
