local Rojo = script:FindFirstAncestor("Rojo")
local Plugin = Rojo.Plugin

local Settings = require(Plugin.Settings)
local Types = require(Plugin.Types)

local DeletionGuard = {}

local function resolve(instanceMap, entry)
	if Types.RbxId(entry) then
		return instanceMap.fromIds[entry]
	end
	return entry
end

function DeletionGuard.check(patch, instanceMap): (boolean, number, { Instance })
	if not Settings:get("deletionGuard") then
		return false, 0, {}
	end

	local removed = 0
	local perParent = {}
	for _, entry in patch.removed do
		removed += 1
		local instance = resolve(instanceMap, entry)
		local parent = instance and instance.Parent
		if parent then
			perParent[parent] = (perParent[parent] or 0) + 1
		end
	end

	local emptied = {}
	for parent, count in perParent do
		if count >= 2 and count >= #parent:GetChildren() then
			table.insert(emptied, parent)
		end
	end

	return removed >= Settings:get("deletionGuardThreshold") or #emptied > 0, removed, emptied
end

function DeletionGuard.withoutRemovals(patch)
	local kept = table.clone(patch)
	kept.removed = {}
	return kept
end

function DeletionGuard.onlyRemovals(patch)
	return {
		removed = table.clone(patch.removed),
		added = {},
		updated = {},
	}
end

function DeletionGuard.describe(count: number, emptied: { Instance }): string
	if #emptied > 0 then
		return string.format("%d instances, emptying %s", count, emptied[1]:GetFullName())
	end
	return string.format("%d instances", count)
end

return DeletionGuard
