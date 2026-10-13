local Rojo = script:FindFirstAncestor("Rojo")
local Plugin = Rojo.Plugin
local Packages = Rojo.Packages

local Roact = require(Packages.Roact)

local Theme = require(Plugin.App.Theme)

local e = Roact.createElement

local function SyncHistory(props)
	return Theme.with(function(theme)
		local rows = {
			Layout = e("UIListLayout", {
				SortOrder = Enum.SortOrder.LayoutOrder,
				Padding = UDim.new(0, 8),
			}),
			Padding = e("UIPadding", {
				PaddingLeft = UDim.new(0, 8),
				PaddingRight = UDim.new(0, 8),
				PaddingTop = UDim.new(0, 8),
				PaddingBottom = UDim.new(0, 8),
			}),
		}
		local entries = props.entries or {}
		if #entries == 0 then
			rows.Empty = e("TextLabel", {
				Text = "No syncs yet this session.",
				FontFace = theme.Font.Main,
				TextSize = theme.TextSize.Body,
				TextColor3 = theme.SubTextColor,
				BackgroundTransparency = 1,
				Size = UDim2.new(1, 0, 0, theme.TextSize.Body + 4),
				TextXAlignment = Enum.TextXAlignment.Left,
			})
		end
		for index, entry in entries do
			rows["Entry" .. index] = e("Frame", {
				LayoutOrder = index,
				BackgroundTransparency = 1,
				Size = UDim2.new(1, 0, 0, 0),
				AutomaticSize = Enum.AutomaticSize.Y,
			}, {
				Layout = e("UIListLayout", {
					SortOrder = Enum.SortOrder.LayoutOrder,
					Padding = UDim.new(0, 2),
				}),
				Time = e("TextLabel", {
					LayoutOrder = 1,
					Text = entry.time,
					FontFace = theme.Font.Bold,
					TextSize = theme.TextSize.Body,
					TextColor3 = theme.BrandColor,
					BackgroundTransparency = 1,
					Size = UDim2.new(1, 0, 0, theme.TextSize.Body + 2),
					TextXAlignment = Enum.TextXAlignment.Left,
				}),
				Summary = e("TextLabel", {
					LayoutOrder = 2,
					Text = entry.summary,
					FontFace = theme.Font.Code,
					TextSize = theme.TextSize.Small,
					TextColor3 = theme.TextColor,
					BackgroundTransparency = 1,
					TextWrapped = true,
					TextXAlignment = Enum.TextXAlignment.Left,
					TextYAlignment = Enum.TextYAlignment.Top,
					Size = UDim2.new(1, 0, 0, 0),
					AutomaticSize = Enum.AutomaticSize.Y,
				}),
			})
		end
		return e("ScrollingFrame", {
			Size = UDim2.fromScale(1, 1),
			BackgroundColor3 = theme.BackgroundColor,
			BorderSizePixel = 0,
			CanvasSize = UDim2.new(0, 0, 0, 0),
			AutomaticCanvasSize = Enum.AutomaticSize.Y,
			ScrollBarThickness = 6,
		}, rows)
	end)
end

return SyncHistory
