local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")

local RojoxSignal = {}

RojoxSignal.BaseName = "__Rojox_Signal"

function RojoxSignal.name(): string
	local player = Players.LocalPlayer
	if player ~= nil and #Players:GetPlayers() > 0 then
		return RojoxSignal.BaseName .. "_" .. tostring(player.UserId)
	end
	return RojoxSignal.BaseName
end

function RojoxSignal.start(handlers: { [string]: (request: { [string]: any }) -> { [string]: any } }): () -> ()
	if not RunService:IsEdit() then
		return function() end
	end

	local name = RojoxSignal.name()
	local existing = ServerStorage:FindFirstChild(name)
	if existing ~= nil then
		existing:Destroy()
	end

	local signal = Instance.new("BindableFunction")
	signal.Name = name
	signal.Archivable = false
	signal.OnInvoke = function(request)
		if type(request) == "string" then
			request = { action = request }
		end
		if type(request) ~= "table" then
			return { ok = false, error = 'Send a table such as { action = "connect", port = 34873 }' }
		end
		local handler = handlers[request.action]
		if handler == nil then
			local actions = {}
			for action in handlers do
				table.insert(actions, action)
			end
			table.sort(actions)
			return {
				ok = false,
				error = `Unknown action '{tostring(request.action)}', expected one of {table.concat(actions, ", ")}`,
			}
		end
		return handler(request)
	end
	signal.Parent = ServerStorage

	return function()
		signal:Destroy()
	end
end

return RojoxSignal
