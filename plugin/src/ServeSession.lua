local StudioService = game:GetService("StudioService")
local RunService = game:GetService("RunService")
local ChangeHistoryService = game:GetService("ChangeHistoryService")
local SerializationService = game:GetService("SerializationService")
local Selection = game:GetService("Selection")
local ScriptEditorService = game:GetService("ScriptEditorService")

local Packages = script.Parent.Parent.Packages
local Log = require(Packages.Log)
local Fmt = require(Packages.Fmt)
local t = require(Packages.t)
local Promise = require(Packages.Promise)
local Timer = require(script.Parent.Timer)

local ChangeBatcher = require(script.Parent.ChangeBatcher)
local encodePatchUpdate = require(script.Parent.ChangeBatcher.encodePatchUpdate)
local InstanceMap = require(script.Parent.InstanceMap)
local PatchSet = require(script.Parent.PatchSet)
local Reconciler = require(script.Parent.Reconciler)
local strict = require(script.Parent.strict)
local Settings = require(script.Parent.Settings)
local orderSwaps = require(script.Parent.orderSwaps)
local DeletionGuard = require(script.Parent.DeletionGuard)
local RojoxArchive = require(script.Parent.RojoxArchive)
local RojoxMirror = require(script.Parent.RojoxMirror)
local RojoxOwned = require(script.Parent.RojoxOwned)
local RojoxPortFormat = require(script.Parent.RojoxPortFormat)

local Status = strict("Session.Status", {
	NotStarted = "NotStarted",
	Connecting = "Connecting",
	Connected = "Connected",
	Disconnected = "Disconnected",
})

local function debugPatch(object)
	return Fmt.debugify(object, function(patch, output)
		output:writeLine("Patch {{")
		output:indent()

		for removed in ipairs(patch.removed) do
			output:writeLine("Remove ID {}", removed)
		end

		for id, added in pairs(patch.added) do
			output:writeLine("Add ID {} {:#?}", id, added)
		end

		for _, updated in ipairs(patch.updated) do
			output:writeLine("Update ID {} {:#?}", updated.id, updated)
		end

		output:unindent()
		output:write("}")
	end)
end

local function attemptReparent(instance, parent)
	return pcall(function()
		instance.Parent = parent
	end)
end

local HEARTBEAT_SECONDS = 5
local HEARTBEAT_TIMEOUT = 4
local HEARTBEAT_MISSES = 2
local LOST_PREFIX = "Rojox lost the sync connection: "
local PORT_PREFIX = "RojoPortFormat stopped the sync: "
local HISTORY_LIMIT = 50

local ServeSession = {}
ServeSession.__index = ServeSession

ServeSession.Status = Status
ServeSession.LostPrefix = LOST_PREFIX
ServeSession.PortPrefix = PORT_PREFIX

local validateServeOptions = t.strictInterface({
	apiContext = t.table,
	twoWaySync = t.boolean,
})

function ServeSession.new(options)
	assert(validateServeOptions(options))

	-- Declare self ahead of time to capture it in a closure
	local self
	local function onInstanceChanged(instance, propertyName)
		if not self.__twoWaySync then
			if self.__owned ~= nil and propertyName == "Source" and not self:__matchesSynced(instance) then
				self.__owned:queue(instance)
			end
			return
		end

		self.__changeBatcher:add(instance, propertyName)
	end

	local function onChangesFlushed(patch)
		self.__apiContext:write(patch)
	end

	local instanceMap = InstanceMap.new(onInstanceChanged)
	local changeBatcher = ChangeBatcher.new(instanceMap, onChangesFlushed)
	local reconciler = Reconciler.new(instanceMap)

	local connections = {}

	local connection = StudioService:GetPropertyChangedSignal("ActiveScript"):Connect(function()
		local activeScript = StudioService.ActiveScript

		if activeScript ~= nil then
			self:__onActiveScriptChanged(activeScript)
		end
	end)
	table.insert(connections, connection)

	self = {
		__status = Status.NotStarted,
		__apiContext = options.apiContext,
		__twoWaySync = options.twoWaySync,
		__reconciler = reconciler,
		__instanceMap = instanceMap,
		__changeBatcher = changeBatcher,
		__statusChangedCallback = nil,
		__connections = connections,
		__precommitCallbacks = {},
		__postcommitCallbacks = {},
		__updateLoadingText = function() end,
		__heldRemovalsCallback = nil,
		__overwriteCallback = nil,
		__portCallback = nil,
		__syncedSource = setmetatable({}, { __mode = "k" }),
		__rootInstanceId = nil,
		__serverInfo = nil,
		__mirror = nil,
		__owned = nil,
		__keptOnConnect = {},
		__ownedSettingListener = nil,
		__history = {},
		__initialSyncDone = false,
	}

	setmetatable(self, ServeSession)

	return self
end

function ServeSession:__fmtDebug(output)
	output:writeLine("ServeSession {{")
	output:indent()

	output:writeLine("API Context: {:#?}", self.__apiContext)
	output:writeLine("Instances: {:#?}", self.__instanceMap)

	output:unindent()
	output:write("}")
end

function ServeSession:getStatus()
	return self.__status
end

function ServeSession:onStatusChanged(callback)
	self.__statusChangedCallback = callback
end

function ServeSession:setConfirmCallback(callback)
	self.__userConfirmCallback = callback
end

function ServeSession:__startHeartbeat()
	if not Settings:get("syncHeartbeat") then
		return
	end
	task.spawn(function()
		local misses = 0
		while self.__status == Status.Connected do
			task.wait(HEARTBEAT_SECONDS)
			if self.__status ~= Status.Connected then
				break
			end
			local ok, err = self.__apiContext:ping():timeout(HEARTBEAT_TIMEOUT):await()
			if ok then
				misses = 0
				continue
			end
			misses += 1
			local restarted = typeof(err) == "string" and string.find(err, "restarted") ~= nil
			if (misses >= HEARTBEAT_MISSES or restarted) and self.__status == Status.Connected then
				self:__stopInternal(LOST_PREFIX .. tostring(err))
				break
			end
		end
	end)
end

function ServeSession:__startMirror(serverInfo)
	local rojoxInfo = serverInfo.rojox
	if not Settings:get("mirror") or rojoxInfo == nil or rojoxInfo.mirrorRoots == nil then
		return
	end
	if #rojoxInfo.mirrorRoots == 0 then
		return
	end
	self.__mirror = RojoxMirror.new(self.__apiContext, rojoxInfo.mirrorRoots)
	self.__mirror:start()
end

function ServeSession:__startOwned(serverInfo)
	local rojoxInfo = serverInfo.rojox
	if self.__ownedSettingListener == nil then
		self.__ownedSettingListener = Settings:onChanged("studioOwned", function(enabled)
			if self.__status ~= Status.Connected then
				return
			end
			if enabled then
				self:__startOwned(self.__serverInfo)
			elseif self.__owned ~= nil then
				self.__owned:flush()
				self.__owned:stop()
				self.__owned = nil
				Log.info("[Rojox] Balance Mode off: owned folders sync from disk again")
			end
		end)
	end
	if self.__owned ~= nil or not Settings:get("studioOwned") then
		return
	end
	if rojoxInfo == nil or rojoxInfo.ownedRoots == nil or #rojoxInfo.ownedRoots == 0 then
		return
	end
	self.__owned = RojoxOwned.new(self.__instanceMap, rojoxInfo.ownedRoots, function(instance)
		if self:__matchesSynced(instance) then
			return
		end
		self.__changeBatcher:add(instance, "Source")
		self:__recordSource(instance)
	end)
	Log.info("[Rojox] Studio owns {} folder(s): their script edits are written to disk", #rojoxInfo.ownedRoots)
	for _, instance in self.__keptOnConnect do
		if instance.Parent ~= nil then
			self.__changeBatcher:add(instance, "Source")
		end
	end
	table.clear(self.__keptOnConnect)
end

local function editorSource(instance: Instance): string?
	local ok, source = pcall(ScriptEditorService.GetEditorSource, ScriptEditorService, instance)
	return if ok then source else nil
end

local function sourceText(value): string?
	if typeof(value) == "string" then
		return value
	end
	if typeof(value) == "table" then
		local _, inner = next(value)
		if typeof(inner) == "string" then
			return inner
		end
	end
	return nil
end

function ServeSession:__keepOwnedOnConnect(patch, serverInfo)
	local rojoxInfo = serverInfo.rojox
	if not Settings:get("studioOwned") or not Settings:get("ownedStudioWinsOnConnect") then
		return
	end
	if rojoxInfo == nil or rojoxInfo.ownedRoots == nil or #rojoxInfo.ownedRoots == 0 then
		return
	end
	local owned = RojoxOwned.new(self.__instanceMap, rojoxInfo.ownedRoots, function() end)
	local diskVersions = {}
	for index = #patch.updated, 1, -1 do
		local update = patch.updated[index]
		local changed = update.changedProperties
		local instance = self.__instanceMap.fromIds[update.id]
		if changed == nil or changed.Source == nil or instance == nil then
			continue
		end
		if not instance:IsA("LuaSourceContainer") or not owned:isOwned(instance) then
			continue
		end
		local diskSource = sourceText(changed.Source)
		if diskSource ~= nil then
			table.insert(diskVersions, { Instance = instance, Source = diskSource })
		end
		table.insert(self.__keptOnConnect, instance)
		changed.Source = nil
		if next(changed) == nil and update.changedName == nil and update.changedClassName == nil then
			table.remove(patch.updated, index)
		end
	end
	if #self.__keptOnConnect > 0 then
		RojoxArchive.storeSources(diskVersions, "disk versions replaced by Studio on connect")
		Log.warn(
			"[Rojox] Kept Studio's version of {} owned script(s) on connect and wrote them to disk; the disk versions are in ServerStorage.{}",
			#self.__keptOnConnect,
			RojoxArchive.FolderName
		)
	end
end

function ServeSession:getOwnedNames(): { string }
	local rojoxInfo = self.__serverInfo and self.__serverInfo.rojox
	local names = {}
	if rojoxInfo == nil or rojoxInfo.ownedRoots == nil then
		return names
	end
	for _, id in rojoxInfo.ownedRoots do
		local instance = self.__instanceMap.fromIds[id]
		if instance ~= nil then
			table.insert(names, instance.Name)
		end
	end
	return names
end

function ServeSession:__matchesSynced(instance)
	local ok, source = pcall(function()
		return instance.Source
	end)
	return ok and self.__syncedSource[instance] ~= nil and self.__syncedSource[instance] == source
end

function ServeSession:__keepOwnedEdits(patch)
	local owned = self.__owned
	if owned == nil then
		return
	end
	for _, update in patch.updated do
		local changed = update.changedProperties
		local instance = self.__instanceMap.fromIds[update.id]
		if changed == nil or changed.Source == nil or instance == nil or not owned:isOwned(instance) then
			continue
		end
		if owned:isPending(instance) then
			changed.Source = nil
			Log.warn("[Rojox] Kept the Studio edit of {}; it will be written to disk", instance:GetFullName())
			owned:queue(instance)
		elseif sourceText(changed.Source) == editorSource(instance) then
			changed.Source = nil
			self:__recordSource(instance)
		end
	end
end

function ServeSession:mirrorNow(): boolean
	if self.__mirror == nil then
		return false
	end
	self.__mirror:markAll()
	task.spawn(self.__mirror.flush, self.__mirror)
	return true
end

function ServeSession:getHistory()
	return table.clone(self.__history)
end

function ServeSession:getServerInfo()
	return self.__serverInfo
end

function ServeSession:setOverwriteCallback(callback)
	self.__overwriteCallback = callback
end

function ServeSession:__recordSource(instance)
	if instance ~= nil and instance:IsA("LuaSourceContainer") then
		local ok, source = pcall(function()
			return instance.Source
		end)
		if ok then
			self.__syncedSource[instance] = source
		end
	end
end

function ServeSession:__recordAllSources()
	for instance in self.__instanceMap.fromInstances do
		self:__recordSource(instance)
	end
end

function ServeSession:__protectStudioWork(patch)
	if not Settings:get("archiveOnSync") then
		return
	end

	local removed = {}
	for _, entry in patch.removed do
		local instance = if typeof(entry) == "Instance" then entry else self.__instanceMap.fromIds[entry]
		if instance ~= nil then
			table.insert(removed, instance)
		end
	end
	if not self.__initialSyncDone then
		RojoxArchive.store(removed, "removed by initial sync")
	else
		RojoxArchive.store(RojoxArchive.withStudioEdits(removed, self.__syncedSource), "Studio edits deleted by sync")
	end

	if self.__twoWaySync then
		return
	end
	local overwritten = {}
	for _, update in patch.updated do
		local instance = self.__instanceMap.fromIds[update.id]
		if instance ~= nil and update.changedProperties ~= nil and update.changedProperties.Source ~= nil then
			table.insert(overwritten, instance)
		end
	end
	local edited = if self.__initialSyncDone
		then RojoxArchive.withStudioEdits(overwritten, self.__syncedSource)
		else overwritten
	if #edited > 0 then
		local _, batch = RojoxArchive.store(edited, "Studio edits overwritten by sync")
		if self.__overwriteCallback then
			self.__overwriteCallback(edited, batch)
		end
	end
end

function ServeSession:__recordPatchSources(patch)
	for _, update in patch.updated do
		if update.changedProperties ~= nil and update.changedProperties.Source ~= nil then
			self:__recordSource(self.__instanceMap.fromIds[update.id])
		end
	end
	for id in patch.added do
		self:__recordSource(self.__instanceMap.fromIds[id])
	end
end

function ServeSession:verify()
	if self.__status ~= Status.Connected or self.__rootInstanceId == nil then
		return Promise.reject("Not connected")
	end
	return self.__apiContext:read({ self.__rootInstanceId }):andThen(function(readResponseBody)
		local checked, differing, missing = 0, {}, {}
		for id, virtualInstance in readResponseBody.instances do
			local encoded = virtualInstance.Properties and virtualInstance.Properties.Source
			if encoded == nil then
				continue
			end
			checked += 1
			local instance = self.__instanceMap.fromIds[id]
			if instance == nil then
				table.insert(missing, virtualInstance.Name)
				continue
			end
			local _, diskSource = next(encoded)
			local ok, studioSource = pcall(function()
				return (instance :: any).Source
			end)
			if ok and studioSource ~= diskSource then
				table.insert(differing, instance:GetFullName())
			end
		end
		table.sort(differing)
		return { Checked = checked, Differing = differing, Missing = missing }
	end)
end

function ServeSession:setHeldRemovalsCallback(callback)
	self.__heldRemovalsCallback = callback
end

function ServeSession:applyHeldRemovals(patch)
	if self.__status ~= Status.Connected then
		return
	end
	self:__applyPatch(patch)
end

function ServeSession:setUpdateLoadingTextCallback(callback)
	self.__updateLoadingText = callback
end

function ServeSession:setLoadingText(text: string)
	self.__updateLoadingText(text)
end

--[=[
	Hooks a function to run before patch application.
	The provided function is called with the incoming patch and an InstanceMap
	as parameters.
]=]
function ServeSession:hookPrecommit(callback)
	table.insert(self.__precommitCallbacks, callback)
	Log.trace("Added precommit callback: {}", callback)

	return function()
		-- Remove the callback from the list
		for i, cb in self.__precommitCallbacks do
			if cb == callback then
				table.remove(self.__precommitCallbacks, i)
				Log.trace("Removed precommit callback: {}", callback)
				break
			end
		end
	end
end

--[=[
	Hooks a function to run after patch application.
	The provided function is called with the applied patch, the current
	InstanceMap, and a PatchSet containing any unapplied changes.
]=]
function ServeSession:hookPostcommit(callback)
	table.insert(self.__postcommitCallbacks, callback)
	Log.trace("Added postcommit callback: {}", callback)

	return function()
		-- Remove the callback from the list
		for i, cb in self.__postcommitCallbacks do
			if cb == callback then
				table.remove(self.__postcommitCallbacks, i)
				Log.trace("Removed postcommit callback: {}", callback)
				break
			end
		end
	end
end

function ServeSession:start()
	self:__setStatus(Status.Connecting)
	self:setLoadingText("Connecting to server...")

	self.__apiContext
		:connect()
		:andThen(function(serverInfo)
			self:setLoadingText("Loading initial data from server...")
			return self:__initialSync(serverInfo):andThen(function()
				self:setLoadingText("Starting sync loop...")
				self:__setStatus(Status.Connected, serverInfo.projectName)
				self:__startHeartbeat()
				self:__startMirror(serverInfo)
				self:__startOwned(serverInfo)
				self:__applyGameAndPlaceId(serverInfo)

				return self.__apiContext:connectWebSocket({
					["messages"] = function(messagesPacket)
						if self.__status == Status.Disconnected then
							return
						end

						Log.debug("Received {} messages from Rojo server", #messagesPacket.messages)

						for _, message in messagesPacket.messages do
							local guarded, count, emptied = DeletionGuard.check(message, self.__instanceMap)
							if guarded and self.__heldRemovalsCallback then
								self:__applyPatch(DeletionGuard.withoutRemovals(message))
								self.__heldRemovalsCallback(
									DeletionGuard.onlyRemovals(message),
									DeletionGuard.describe(count, emptied)
								)
							else
								self:__applyPatch(message)
							end
						end
						self.__apiContext:setMessageCursor(messagesPacket.messageCursor)
					end,
				})
			end)
		end)
		:catch(function(err)
			if self.__status ~= Status.Disconnected then
				self:__stopInternal(err)
			end
		end)
end

function ServeSession:stop()
	self:__stopInternal()
end

function ServeSession:__applyGameAndPlaceId(serverInfo)
	if serverInfo.gameId ~= nil then
		game:SetUniverseId(serverInfo.gameId)
	end

	if serverInfo.placeId ~= nil then
		game:SetPlaceId(serverInfo.placeId)
	end
end

function ServeSession:__onActiveScriptChanged(activeScript)
	if not Settings:get("openScriptsExternally") then
		Log.trace("Not opening script {} because feature not enabled.", activeScript)

		return
	end

	if self.__status ~= Status.Connected then
		Log.trace("Not opening script {} because session is not connected.", activeScript)

		return
	end

	local scriptId = self.__instanceMap.fromInstances[activeScript]
	if scriptId == nil then
		Log.trace("Not opening script {} because it is not known by Rojo.", activeScript)

		return
	end

	Log.debug("Trying to open script {} externally...", activeScript)

	-- Force-close the script inside Studio... with a small delay in the middle
	-- to prevent Studio from crashing.
	spawn(function()
		local existingParent = activeScript.Parent
		activeScript.Parent = nil

		for _ = 1, 3 do
			RunService.Heartbeat:Wait()
		end

		activeScript.Parent = existingParent
	end)

	-- Notify the Rojo server to open this script
	self.__apiContext:open(scriptId)
end

function ServeSession:__replaceInstances(idList)
	if #idList == 0 then
		return true, PatchSet.newEmpty()
	end
	-- It would be annoying if selection went away, so we try to preserve it.
	local selection = Selection:Get()
	local selectionMap = {}
	for i, instance in selection do
		selectionMap[instance] = i
	end

	-- TODO: Should we do this in multiple requests so we can more granularly mark failures?
	local modelSuccess, replacements = self.__apiContext
		:serialize(idList)
		:andThen(function(response)
			Log.debug("Deserializing results from serialize endpoint")
			local objects = SerializationService:DeserializeInstancesAsync(response.modelContents)
			if not objects[1] then
				return Promise.reject("Serialize endpoint did not deserialize into any Instances")
			end
			if #objects[1]:GetChildren() ~= #idList then
				return Promise.reject("Serialize endpoint did not return the correct number of Instances")
			end

			local instanceMap = {}
			for _, item in objects[1]:GetChildren() do
				instanceMap[item.Name] = item.Value
			end
			return instanceMap
		end)
		:await()

	local refSuccess, refPatch = self.__apiContext
		:refPatch(idList)
		:andThen(function(response)
			return response.patch
		end)
		:await()

	if not (modelSuccess and refSuccess) then
		return false
	end

	-- Roblox appends to GetChildren() on every reparent, so the order in which
	-- we re-parent replacements determines their final sibling order.
	-- We process ancestors before descendants (so each replacement's
	-- parent already exists when we re-parent it) and siblings in their original
	-- GetChildren() order. Because the loop below moves the old instance's
	-- children into the replacement *before* re-parenting the replacement, this
	-- rebuilds GetChildren() exactly as it was before the swap.
	local swaps = {}
	for id, replacement in replacements do
		local oldInstance = self.__instanceMap.fromIds[id]
		if not oldInstance then
			-- TODO: Why would this happen?
			Log.warn("Instance {} not found in InstanceMap during sync replacement", id)
			continue
		end

		table.insert(swaps, {
			id = id,
			replacement = replacement,
			oldInstance = oldInstance,
		})
	end

	for _, swap in orderSwaps(swaps) do
		local id, replacement, oldInstance = swap.id, swap.replacement, swap.oldInstance

		self.__instanceMap:insert(id, replacement)
		Log.trace("Swapping Instance {} out via api/models/ endpoint", id)
		local oldParent = oldInstance.Parent
		for _, child in oldInstance:GetChildren() do
			-- Some children cannot be reparented, such as a TouchTransmitter
			local reparentSuccess, reparentError = attemptReparent(child, replacement)
			if not reparentSuccess then
				Log.warn(
					"Could not reparent child {} of instance {} during sync replacement: {}",
					child.Name,
					oldInstance.Name,
					reparentError
				)
			end
		end

		-- ChangeHistoryService doesn't like it if an Instance has been
		-- Destroyed. So, we have to accept the potential memory hit and
		-- just set the parent to `nil`.
		local deleteSuccess, deleteError = attemptReparent(oldInstance, nil)
		local replaceSuccess, replaceError = attemptReparent(replacement, oldParent)

		if not (deleteSuccess and replaceSuccess) then
			Log.warn(
				"Could not swap instances {} and {} during sync replacement: {}",
				oldInstance.Name,
				replacement.Name,
				(deleteError or "") .. "\n" .. (replaceError or "")
			)

			-- We need to revert the failed swap to avoid losing the old instance and children.
			for _, child in replacement:GetChildren() do
				attemptReparent(child, oldInstance)
			end
			attemptReparent(oldInstance, oldParent)

			-- Our replacement should never have existed in the first place, so we can just destroy it.
			replacement:Destroy()
			continue
		end

		if selectionMap[oldInstance] then
			-- This is a bit funky, but it saves the order of Selection
			-- which might matter for some use cases.
			selection[selectionMap[oldInstance]] = replacement
		end
	end

	local patchApplySuccess, unappliedPatch = pcall(self.__reconciler.applyPatch, self.__reconciler, refPatch)
	if patchApplySuccess then
		Selection:Set(selection)
		return true, unappliedPatch
	else
		error(unappliedPatch)
	end
end

function ServeSession:__applyPatch(patch)
	local patchTimestamp = DateTime.now():FormatLocalTime("LTS", "en-us")
	if not PatchSet.isEmpty(patch) then
		local summary = PatchSet.humanSummary(self.__instanceMap, patch)
		table.insert(self.__history, 1, { time = patchTimestamp, summary = summary })
		if #self.__history > HISTORY_LIMIT then
			table.remove(self.__history)
		end
		if Settings:get("syncLog") then
			Log.info("[Rojox {}] {}", patchTimestamp, summary)
		end
	end
	local historyRecording = ChangeHistoryService:TryBeginRecording("Rojo: Patch " .. patchTimestamp)
	if not historyRecording then
		-- There can only be one recording at a time
		Log.debug("Failed to begin history recording for " .. patchTimestamp .. ". Another recording is in progress.")
	end

	Timer.start("precommitCallbacks")
	-- Precommit callbacks must be serial in order to obey the contract that
	-- they execute before commit
	for _, callback in self.__precommitCallbacks do
		local success, err = pcall(callback, patch, self.__instanceMap)
		if not success then
			Log.warn("Precommit hook errored: {}", err)
		end
	end
	Timer.stop()

	self:__keepOwnedEdits(patch)
	self:__protectStudioWork(patch)

	local patchApplySuccess, unappliedPatch = pcall(self.__reconciler.applyPatch, self.__reconciler, patch)
	if patchApplySuccess then
		self:__recordPatchSources(patch)
	end
	if not patchApplySuccess then
		if historyRecording then
			ChangeHistoryService:FinishRecording(historyRecording, Enum.FinishRecordingOperation.Commit)
		end
		-- This might make a weird stack trace but the only way applyPatch can
		-- fail is if a bug occurs so it's probably fine.
		error(unappliedPatch)
	end

	if Settings:get("enableSyncFallback") and not PatchSet.isEmpty(unappliedPatch) then
		-- Some changes did not apply, let's try replacing them instead
		local addedIdList = PatchSet.addedIdList(unappliedPatch)
		local updatedIdList = PatchSet.updatedIdList(unappliedPatch)

		Log.debug("ServeSession:__replaceInstances(unappliedPatch.added)")
		Timer.start("ServeSession:__replaceInstances(unappliedPatch.added)")
		local addSuccess, unappliedAddedRefs = self:__replaceInstances(addedIdList)
		Timer.stop()

		Log.debug("ServeSession:__replaceInstances(unappliedPatch.updated)")
		Timer.start("ServeSession:__replaceInstances(unappliedPatch.updated)")
		local updateSuccess, unappliedUpdateRefs = self:__replaceInstances(updatedIdList)
		Timer.stop()

		-- Update the unapplied patch to reflect which Instances were replaced successfully
		if addSuccess then
			table.clear(unappliedPatch.added)
			PatchSet.assign(unappliedPatch, unappliedAddedRefs)
		end
		if updateSuccess then
			table.clear(unappliedPatch.updated)
			PatchSet.assign(unappliedPatch, unappliedUpdateRefs)
		end
	end

	if not PatchSet.isEmpty(unappliedPatch) then
		Log.debug(
			"Could not apply all changes requested by the Rojo server:\n{}",
			PatchSet.humanSummary(self.__instanceMap, unappliedPatch)
		)
	end

	Timer.start("postcommitCallbacks")
	-- Postcommit callbacks can be called with spawn since regardless of firing order, they are
	-- guaranteed to be called after the commit
	for _, callback in self.__postcommitCallbacks do
		task.spawn(function()
			local success, err = pcall(callback, patch, self.__instanceMap, unappliedPatch)
			if not success then
				Log.warn("Postcommit hook errored: {}", err)
			end
		end)
	end
	Timer.stop()

	if historyRecording then
		ChangeHistoryService:FinishRecording(historyRecording, Enum.FinishRecordingOperation.Commit)
	end
end

function ServeSession:setPortCallback(callback)
	self.__portCallback = callback
end

function ServeSession:__portStudioWork(serverInfo)
	local entries, fileError = RojoxPortFormat.collect()
	if fileError ~= nil then
		return Promise.reject(
			PORT_PREFIX .. string.format("ServerStorage.%s could not be read: %s", RojoxPortFormat.Name, fileError)
		)
	end
	if #entries == 0 then
		return Promise.resolve()
	end
	if serverInfo.rojox == nil or serverInfo.rojox.port ~= true then
		return Promise.reject(
			PORT_PREFIX
				.. string.format(
					"ServerStorage.%s lists %d script(s), but this server cannot write them to disk. Serve with rojox.",
					RojoxPortFormat.Name,
					#entries
				)
		)
	end
	self:setLoadingText(string.format("Writing %d RojoPortFormat script(s) to disk...", #entries))
	return self.__apiContext:port(RojoxPortFormat.request(entries)):andThen(function(body)
		local ported, errors = RojoxPortFormat.settle(entries, body.results)
		for _, message in errors do
			Log.warn("[Rojox] RojoPortFormat: {}", message)
		end
		if #errors > 0 then
			return Promise.reject(
				PORT_PREFIX
					.. string.format(
						"%d path%s in ServerStorage.%s could not be written (see its Errors attribute). The other paths were written; Studio was not synced.",
						#errors,
						if #errors == 1 then "" else "s",
						RojoxPortFormat.Name
					)
			)
		end
		if not body.settled then
			return Promise.reject(
				PORT_PREFIX
					.. "the scripts were written to disk but the server did not pick them up in time. Reconnect."
			)
		end
		Log.info("[Rojox] RojoPortFormat: wrote {} Studio script(s) to disk before syncing", ported)
		if self.__portCallback then
			self.__portCallback(ported)
		end
		return nil
	end)
end

function ServeSession:__initialSync(serverInfo)
	self.__rootInstanceId = serverInfo.rootInstanceId
	self.__serverInfo = serverInfo
	return self:__portStudioWork(serverInfo):andThen(function()
		return self:__initialSyncFromServer(serverInfo)
	end)
end

function ServeSession:__initialSyncFromServer(serverInfo)
	return self.__apiContext:read({ serverInfo.rootInstanceId }):andThen(function(readResponseBody)
		-- Tell the API Context that we're up-to-date with the version of
		-- the tree defined in this response.
		self.__apiContext:setMessageCursor(readResponseBody.messageCursor)

		-- For any instances that line up with the Rojo server's view, start
		-- tracking them in the reconciler.
		Log.trace("Matching existing Roblox instances to Rojo IDs")
		self:setLoadingText("Hydrating instance map...")
		self.__reconciler:hydrate(readResponseBody.instances, serverInfo.rootInstanceId, game)

		-- Calculate the initial patch to apply to the DataModel to catch us
		-- up to what Rojo thinks the place should look like.
		Log.trace("Computing changes that plugin needs to make to catch up to server...")
		self:setLoadingText("Finding differences between server and Studio...")
		local success, catchUpPatch =
			self.__reconciler:diff(readResponseBody.instances, serverInfo.rootInstanceId, game)

		if not success then
			Log.error("Could not compute a diff to catch up to the Rojo server: {:#?}", catchUpPatch)
		else
			self:__keepOwnedOnConnect(catchUpPatch, serverInfo)
		end

		for _, update in catchUpPatch.updated do
			if update.id == self.__instanceMap.fromInstances[game] and update.changedClassName ~= nil then
				-- Non-place projects will try to update the classname of game from DataModel to
				-- something like Folder, ModuleScript, etc. This would fail, so we exit with a clear
				-- message instead of crashing.
				return Promise.reject(
					"Cannot sync a model as a place."
						.. "\nEnsure Rojo is serving a project file that has a DataModel at the root of its tree and try again."
						.. "\nSee project file docs: https://rojo.space/docs/v7/project-format/"
				)
			end
		end

		Log.trace("Computed hydration patch: {:#?}", debugPatch(catchUpPatch))

		local userDecision = "Accept"
		if self.__userConfirmCallback ~= nil then
			userDecision = self.__userConfirmCallback(self.__instanceMap, catchUpPatch, serverInfo)
		end

		if userDecision == "Abort" then
			return Promise.reject("Aborted Rojo sync operation")
		elseif userDecision == "Reject" then
			if not self.__twoWaySync then
				return Promise.reject("Cannot reject sync operation without two-way sync enabled")
			end
			-- The user wants their studio DOM to write back to their Rojo DOM
			-- so we will reverse the patch and send it back

			local inversePatch = PatchSet.newEmpty()

			-- Send back the current properties
			for _, change in catchUpPatch.updated do
				local instance = self.__instanceMap.fromIds[change.id]
				if not instance then
					continue
				end

				local update = encodePatchUpdate(instance, change.id, change.changedProperties)
				table.insert(inversePatch.updated, update)
			end
			-- Add the removed instances back to Rojo
			-- selene:allow(empty_if, unused_variable, empty_loop)
			for _, instance in catchUpPatch.removed do
				-- TODO: Generate ID for our instance and add it to inversePatch.added
			end
			-- Remove the additions we've rejected
			for id, _change in catchUpPatch.added do
				table.insert(inversePatch.removed, id)
			end

			return self.__apiContext:write(inversePatch)
		elseif userDecision == "Accept" then
			self:__applyPatch(catchUpPatch)
			self:__recordAllSources()
			self.__initialSyncDone = true
			return Promise.resolve()
		elseif userDecision == "AcceptKeep" then
			self:__applyPatch(DeletionGuard.withoutRemovals(catchUpPatch))
			self:__recordAllSources()
			self.__initialSyncDone = true
			return Promise.resolve()
		else
			return Promise.reject("Invalid user decision: " .. userDecision)
		end
	end)
end

function ServeSession:__stopInternal(err)
	if self.__mirror ~= nil then
		self.__mirror:stop()
		self.__mirror = nil
	end
	if self.__owned ~= nil then
		self.__owned:stop()
		self.__owned = nil
	end
	if self.__ownedSettingListener ~= nil then
		self.__ownedSettingListener()
		self.__ownedSettingListener = nil
	end
	self:__setStatus(Status.Disconnected, err)
	self.__apiContext:disconnect()
	self.__instanceMap:stop()
	self.__changeBatcher:stop()

	for _, connection in ipairs(self.__connections) do
		connection:Disconnect()
	end
	self.__connections = {}
end

function ServeSession:__setStatus(status, detail)
	self.__status = status

	if self.__statusChangedCallback ~= nil then
		self.__statusChangedCallback(status, detail)
	end
end

return ServeSession
