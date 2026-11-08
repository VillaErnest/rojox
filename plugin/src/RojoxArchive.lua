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

function RojoxArchive.newBatch(reason: string): Folder
	local folder = Instance.new("Folder")
	folder.Name = DateTime.now():FormatLocalTime("YYYY-MM-DD HH:mm:ss", "en-us") .. " " .. reason
	folder.Parent = root()
	return folder
end

local function copyOf(instance: Instance): Instance?
	if instance.Parent == nil or not instance.Archivable then
		return nil
	end
	local ok, copy = pcall(instance.Clone, instance)
	return if ok then copy else nil
end

function RojoxArchive.store(instances: { Instance }, reason: string): (number, Folder?)
	local batch: Folder? = nil
	local stored = 0
	for _, instance in instances do
		local copy = copyOf(instance)
		if copy == nil then
			continue
		end
		batch = batch or RojoxArchive.newBatch(reason)
		copy.Name = instance:GetFullName()
		copy.Parent = batch
		stored += 1
	end
	return stored, batch
end

function RojoxArchive.storeSources(
	entries: { { Instance: Instance, Source: string } },
	reason: string
): (number, Folder?)
	local batch: Folder? = nil
	local stored = 0
	for _, entry in entries do
		local copy = copyOf(entry.Instance)
		if copy == nil then
			continue
		end
		local ok = pcall(function()
			(copy :: any).Source = entry.Source
		end)
		if not ok then
			copy:Destroy()
			continue
		end
		batch = batch or RojoxArchive.newBatch(reason)
		copy.Name = entry.Instance:GetFullName()
		copy.Parent = batch
		stored += 1
	end
	return stored, batch
end

function RojoxArchive.storeTexts(entries: { { Name: string, Source: string } }, reason: string): Folder?
	if #entries == 0 then
		return nil
	end
	local batch = RojoxArchive.newBatch(reason)
	for _, entry in entries do
		local copy = Instance.new("ModuleScript")
		copy.Name = entry.Name
		local ok = pcall(function()
			(copy :: any).Source = entry.Source
		end)
		if ok then
			copy.Parent = batch
		else
			copy:Destroy()
		end
	end
	return batch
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
