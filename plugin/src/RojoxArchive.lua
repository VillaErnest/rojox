local ServerStorage = game:GetService("ServerStorage")

local RojoxArchive = {}

RojoxArchive.FolderName = "RojoxArchive"

local function root(): Folder
	local folder = ServerStorage:FindFirstChild(RojoxArchive.FolderName)
	if folder == nil then
		folder = Instance.new("Folder")
		folder.Name = RojoxArchive.FolderName
		folder.Parent = ServerStorage
	end
	return folder
end

local function editedScripts(instance: Instance, synced: { [Instance]: string }): boolean
	local function edited(candidate: Instance): boolean
		if not candidate:IsA("LuaSourceContainer") then
			return false
		end
		local last = synced[candidate]
		local ok, source = pcall(function()
			return (candidate :: any).Source
		end)
		return ok and last ~= nil and source ~= last
	end
	if edited(instance) then
		return true
	end
	for _, descendant in instance:GetDescendants() do
		if edited(descendant) then
			return true
		end
	end
	return false
end

function RojoxArchive.store(instances: { Instance }, reason: string): (number, Folder?)
	local batch: Folder? = nil
	local stored = 0
	for _, instance in instances do
		if instance.Parent == nil or not instance.Archivable then
			continue
		end
		local ok, copy = pcall(instance.Clone, instance)
		if not ok or copy == nil then
			continue
		end
		if batch == nil then
			local folder = Instance.new("Folder")
			folder.Name = DateTime.now():FormatLocalTime("YYYY-MM-DD HH:mm:ss", "en-us") .. " " .. reason
			folder.Parent = root()
			batch = folder
		end
		copy.Name = instance:GetFullName()
		copy.Parent = batch
		stored += 1
	end
	return stored, batch
end

function RojoxArchive.withStudioEdits(instances: { Instance }, synced: { [Instance]: string }): { Instance }
	local found = {}
	for _, instance in instances do
		if editedScripts(instance, synced) then
			table.insert(found, instance)
		end
	end
	return found
end

return RojoxArchive
