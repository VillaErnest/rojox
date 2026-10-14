local RunService = game:GetService("RunService")

local Rojo = script:FindFirstAncestor("Rojo")
local Packages = Rojo.Packages

local Log = require(Packages.Log)

local SETTLE_SECONDS = 3

local RojoxOwned = {}
RojoxOwned.__index = RojoxOwned

function RojoxOwned.new(instanceMap, rootIds, send)
	local roots = {}
	for _, id in rootIds do
		roots[id] = true
	end
	return setmetatable({
		__instanceMap = instanceMap,
		__roots = roots,
		__send = send,
		__pending = {},
		__generation = 0,
	}, RojoxOwned)
end

function RojoxOwned:isOwned(instance: Instance): boolean
	local current: Instance? = instance
	while current ~= nil do
		local id = self.__instanceMap.fromInstances[current]
		if id ~= nil and self.__roots[id] then
			return true
		end
		current = current.Parent
	end
	return false
end

function RojoxOwned:isPending(instance: Instance): boolean
	return self.__pending[instance] ~= nil
end

function RojoxOwned:queue(instance: Instance)
	if RunService:IsRunning() or not instance:IsA("LuaSourceContainer") or not self:isOwned(instance) then
		return
	end
	self.__generation += 1
	local generation = self.__generation
	self.__pending[instance] = generation
	task.delay(SETTLE_SECONDS, function()
		if self.__pending[instance] ~= generation then
			return
		end
		self.__pending[instance] = nil
		if instance.Parent == nil or self.__instanceMap.fromInstances[instance] == nil then
			return
		end
		Log.info("[Rojox] Writing Studio edit of {} to disk", instance:GetFullName())
		self.__send(instance)
	end)
end

function RojoxOwned:flush()
	local pending = self.__pending
	self.__pending = {}
	self.__generation += 1
	for instance in pending do
		if instance.Parent ~= nil and self.__instanceMap.fromInstances[instance] ~= nil then
			self.__send(instance)
		end
	end
end

function RojoxOwned:stop()
	table.clear(self.__pending)
	self.__generation += 1
end

return RojoxOwned
