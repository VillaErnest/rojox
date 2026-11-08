local ServerStorage = game:GetService("ServerStorage")
local ScriptEditorService = game:GetService("ScriptEditorService")

local RojoxArchive = require(script.Parent.RojoxArchive)

local RojoxPortFormat = {}

RojoxPortFormat.Name = "RojoPortFormat"
RojoxPortFormat.Separator = "/"

RojoxPortFormat.Header = table.concat({
	"--[=[",
	"\tRojoPortFormat: the scripts Rojo copies from Studio to the repo when it connects, before its",
	"\tsync would overwrite them. Rojo reads this file as plain text, so keep to the format exactly.",
	"",
	"\tFormat:",
	"\t- Below this comment: `return {`, then one line per script, then `}`.",
	'\t- Each line is the script\'s path from game in double quotes, names joined by "/", then a comma:',
	'\t      "ServerScriptService/Server/Services/TelemetryService",',
	'\t  Use "/", never ".", because script names can contain dots (AscensionUtils.spec).',
	"\t- Only paths: no keys, no tables, no escapes, no code. A line may end with a -- comment.",
	"\t- One line per script, however often it changes. Only Script, LocalScript and ModuleScript.",
	"",
	"\tRule: whenever you create, edit, rename or delete a script in Studio, add its path here in the",
	"\tsame step. An unlisted Studio edit is replaced by the repo's version on the next sync. A rename",
	"\tor move is two lines, the old path and the new one. Describe the change elsewhere (RojoPortLog);",
	"\tthis file is only the list.",
	"",
	"\tWhat Rojo does with each path, judged from Studio at connect time:",
	"\t- the script is in Studio and in the repo: the repo file gets Studio's source;",
	"\t- it is in Studio only: a new file is written in its parent's folder, so the parent must be a",
	"\t  folder in the repo (to add a module under a single-file module, put it next to it instead);",
	"\t- it is not in Studio: its repo file is deleted.",
	"\tWritten paths are removed from this list and recorded, with the repo's previous text, in the",
	"\tarchive folder in ServerStorage. A path that cannot be written stays here, its reason goes in this",
	"\tscript's Errors attribute, and the sync stops so nothing is overwritten. A file Rojo cannot read stops",
	"\tthe sync the same way.",
	"]=]",
}, "\n")

export type Entry = {
	Key: string,
	Path: { string },
	Script: LuaSourceContainer?,
	LocalError: string?,
}

local function render(keys: { string }): string
	local lines = { RojoxPortFormat.Header, "", "return {" }
	for _, key in keys do
		table.insert(lines, string.format('\t"%s",', key))
	end
	table.insert(lines, "}")
	return table.concat(lines, "\n") .. "\n"
end

function RojoxPortFormat.files(): { Instance }
	local found = {}
	for _, child in ServerStorage:GetChildren() do
		if child.Name == RojoxPortFormat.Name then
			table.insert(found, child)
		end
	end
	if #found == 0 then
		local module = Instance.new("ModuleScript")
		module.Name = RojoxPortFormat.Name
		module.Source = render({})
		module.Parent = ServerStorage
		table.insert(found, module)
	end
	return found
end

local function sourceOf(instance: LuaSourceContainer): string
	local ok, source = pcall(ScriptEditorService.GetEditorSource, ScriptEditorService, instance)
	if ok and typeof(source) == "string" then
		return source
	end
	return (instance :: any).Source
end

function RojoxPortFormat.parse(text: string): ({ string }?, string?)
	local body = string.gsub(text, "%-%-%[(=*)%[.-%]%1%]", "")
	local inner = string.match(body, "^%s*return%s*(%b{})%s*$")
	if inner == nil then
		return nil, "the file must be a block comment followed by `return { ... }` and nothing else"
	end
	inner = string.sub(inner, 2, -2)
	local keys = {}
	local lineNumber = 0
	for line in string.gmatch(inner .. "\n", "(.-)\n") do
		lineNumber += 1
		local code = string.gsub(line, "%-%-.*$", "")
		code = string.match(code, "^%s*(.-)%s*$") or ""
		if code == "" then
			continue
		end
		local key = string.match(code, '^"([^"\\]*)",?$')
		if key == nil then
			return nil, string.format("list line %d is not a quoted path followed by a comma: %s", lineNumber, code)
		end
		table.insert(keys, key)
	end
	return keys, nil
end

local function split(key: string): { string }
	local path = {}
	for _, part in string.split(key, RojoxPortFormat.Separator) do
		local trimmed = string.match(part, "^%s*(.-)%s*$")
		if trimmed ~= nil and trimmed ~= "" then
			table.insert(path, trimmed)
		end
	end
	return path
end

local function resolve(path: { string }): Instance?
	local current: Instance? = game
	for _, name in path do
		if current == nil then
			return nil
		end
		current = current:FindFirstChild(name)
	end
	return current
end

function RojoxPortFormat.collect(): ({ Entry }, string?)
	local keys = {}
	for _, file in RojoxPortFormat.files() do
		if not file:IsA("ModuleScript") then
			return {},
				string.format(
					"a %s named %s is in ServerStorage; it must be a ModuleScript",
					file.ClassName,
					RojoxPortFormat.Name
				)
		end
		local listed, err = RojoxPortFormat.parse(sourceOf(file :: ModuleScript))
		if listed == nil then
			file:SetAttribute("Errors", err)
			return {}, err
		end
		table.move(listed, 1, #listed, #keys + 1, keys)
	end
	local seen = {}
	local entries: { Entry } = {}
	for _, raw in keys do
		local path = split(raw)
		local key = table.concat(path, RojoxPortFormat.Separator)
		if seen[key] then
			continue
		end
		seen[key] = true
		local entry: Entry = { Key = key, Path = path, Script = nil, LocalError = nil }
		local found = if #path > 0 then resolve(path) else nil
		if #path == 0 then
			entry.LocalError = "the path is empty"
		elseif found ~= nil and not found:IsA("LuaSourceContainer") then
			entry.LocalError = string.format("it is a %s in Studio, not a script", found.ClassName)
		elseif found ~= nil then
			entry.Script = found :: LuaSourceContainer
		end
		table.insert(entries, entry)
	end
	return entries, nil
end

function RojoxPortFormat.request(entries: { Entry })
	local list = {}
	for _, entry in entries do
		if entry.LocalError ~= nil then
			continue
		end
		local request = { path = entry.Path }
		if entry.Script ~= nil then
			request.className = entry.Script.ClassName
			request.source = sourceOf(entry.Script)
		end
		table.insert(list, request)
	end
	return list
end

function RojoxPortFormat.settle(entries: { Entry }, results: { any }): (number, { string })
	local byKey = {}
	for _, result in results do
		byKey[table.concat(result.path, RojoxPortFormat.Separator)] = result
	end

	local remaining = {}
	local written = {}
	local previous = {}
	local errors = {}
	for _, entry in entries do
		local result = byKey[entry.Key]
		local message = entry.LocalError
			or (if result == nil then "Rojo did not answer for this path" else result.error)
		if message ~= nil then
			table.insert(remaining, entry.Key)
			table.insert(errors, string.format("%s: %s", entry.Key, message))
			continue
		end
		if result.kind == "Unchanged" then
			continue
		end
		table.insert(written, { Key = entry.Key, Kind = result.kind, File = result.file })
		if result.previous ~= nil then
			table.insert(previous, { Name = entry.Key, Source = result.previous })
		end
	end

	if #written > 0 then
		local batch = RojoxArchive.newBatch("RojoPortFormat paths written to disk")
		for _, item in written do
			local record = Instance.new("StringValue")
			record.Name = item.Key
			record.Value = tostring(item.Kind)
			record:SetAttribute("File", item.File)
			record.Parent = batch
		end
	end
	if #previous > 0 then
		RojoxArchive.storeTexts(previous, "disk versions replaced by RojoPortFormat")
	end

	local files = RojoxPortFormat.files()
	local module = files[1] :: ModuleScript
	module.Source = render(remaining)
	module:SetAttribute("Errors", if #errors > 0 then table.concat(errors, "\n") else nil)
	if #files > 1 then
		local extras = RojoxArchive.newBatch("extra RojoPortFormat files merged into one")
		for index = 2, #files do
			files[index].Parent = extras
		end
	end
	return #written, errors
end

return RojoxPortFormat
