--!strict
--[[
	MoneyGenerator.server.luau
	Генератор денег (простой тайкон)

	Как работает:
	  - каждому игроку при входе выдаётся свой плот (участок)
	  - на плоте есть площадки, наступил на площадку -> купил генератор (если хватает денег)
	  - генераторы каждую секунду капают $ на счёт
	  - у генератора есть ProximityPrompt "Улучшить", каждый уровень даёт больше дохода
	  - всё сохраняется в DataStore (деньги + уровни генераторов)

	Скрипт один и сам строит карту, так что его можно просто кинуть в ServerScriptService
	в пустой плейс и нажать Play. Для сохранений в студии надо включить
	Game Settings -> Security -> Enable Studio Access to API Services, иначе
	DataStore будет ругаться (но игра всё равно запустится, просто без сейва).
]]

local Players = game:GetService("Players")
local DataStoreService = game:GetService("DataStoreService")
local RunService = game:GetService("RunService")

---------------------------------------------------------------------
-- типы
---------------------------------------------------------------------

-- описание одного вида генератора
type GeneratorDef = {
	name: string,
	price: number, -- сколько стоит построить
	income: number, -- доход в секунду на 1 уровне
	color: Color3,
	height: number, -- чисто визуально, чем дороже тем выше
}

-- то что лежит в DataStore
type SaveData = {
	cash: number,
	gens: { [string]: number }, -- номер слота (строкой!) -> уровень
	version: number,
}

-- плот на карте
type Plot = {
	index: number,
	model: Model,
	base: BasePart,
	spawnCFrame: CFrame,
	sign: TextLabel,
	pads: { BasePart },
	builtModels: { [number]: Model }, -- что уже стоит на слотах
	owner: Player?,
}

---------------------------------------------------------------------
-- настройки
---------------------------------------------------------------------

local CONFIG = {
	DATASTORE_NAME = "MoneyGen_v1",
	START_CASH = 25,
	MAX_LEVEL = 25,
	UPGRADE_PRICE_MULT = 1.6, -- во сколько раз дорожает каждый следующий апгрейд
	INCOME_PER_LEVEL = 0.5, -- +50% к базовому доходу за каждый уровень после первого
	AUTOSAVE_EVERY = 60, -- секунд
	PLOT_COUNT = 6,
	PLOT_SIZE = 60,
	PLOT_GAP = 16,
	SAVE_RETRIES = 3,
}

-- генераторы идут по порядку, слот 1 = первый генератор и т.д.
-- цены подбирал на глаз, первый генератор окупается быстро а дальше уже надо ждать
local GENERATORS: { GeneratorDef } = {
	{ name = "Копилка", price = 10, income = 1, color = Color3.fromRGB(255, 170, 190), height = 3 },
	{ name = "Лимонадная", price = 75, income = 5, color = Color3.fromRGB(255, 230, 90), height = 4 },
	{ name = "Банкомат", price = 400, income = 20, color = Color3.fromRGB(120, 200, 255), height = 5 },
	{ name = "Майнинг-ферма", price = 2000, income = 80, color = Color3.fromRGB(120, 255, 160), height = 6 },
	{ name = "Печатный станок", price = 10000, income = 350, color = Color3.fromRGB(80, 160, 90), height = 7 },
	{ name = "Золотой рудник", price = 60000, income = 1500, color = Color3.fromRGB(255, 200, 40), height = 9 },
}

-- в неопубликованном плейсе GetDataStore сразу кидает ошибку и скрипт умирает целиком,
-- поэтому через pcall. store = nil значит играем без сохранений
local store: DataStore? = nil
do
	local ok, result = pcall(function()
		return DataStoreService:GetDataStore(CONFIG.DATASTORE_NAME)
	end)
	if ok then
		store = result
	else
		warn("[MoneyGen] DataStore недоступен: " .. tostring(result))
	end
end

-- данные игроков пока они в игре
local sessionData: { [Player]: SaveData } = {}
-- если загрузка упала, то сохранять НЕЛЬЗЯ, а то затрём нормальный сейв пустым
local loadFailed: { [Player]: boolean } = {}
local playerPlot: { [Player]: Plot } = {}
local plots: { Plot } = {}

-- чтобы касание площадки не срабатывало по 30 раз в секунду
local lastPadTouch: { [Player]: number } = {}

---------------------------------------------------------------------
-- мелкие хелперы
---------------------------------------------------------------------

-- 1234567 -> "1.23M", чтобы на табличках не было простыни цифр
local function formatMoney(n: number): string
	local suffixes = { "", "K", "M", "B", "T", "Qa" }
	local i = 1
	while n >= 1000 and i < #suffixes do
		n /= 1000
		i += 1
	end
	if i == 1 then
		return "$" .. tostring(math.floor(n))
	end
	-- string.format с %.2f иногда выдаёт 1.00K, убираю хвостовые нули
	local s = string.format("%.2f", n):gsub("%.?0+$", "")
	return "$" .. s .. suffixes[i]
end

local function getIncome(def: GeneratorDef, level: number): number
	return def.income * (1 + (level - 1) * CONFIG.INCOME_PER_LEVEL)
end

local function getUpgradeCost(def: GeneratorDef, level: number): number
	-- level это текущий уровень, считаем цену перехода на следующий
	return math.floor(def.price * CONFIG.UPGRADE_PRICE_MULT ^ level)
end

local function newPart(props: { [string]: any }): Part
	local p = Instance.new("Part")
	p.Anchored = true
	p.TopSurface = Enum.SurfaceType.Smooth
	p.BottomSurface = Enum.SurfaceType.Smooth
	for k, v in props do
		(p :: any)[k] = v
	end
	return p
end

local function makeBillboard(parent: Instance, height: number, size: UDim2): TextLabel
	local bb = Instance.new("BillboardGui")
	bb.Size = size
	bb.StudsOffset = Vector3.new(0, height, 0)
	bb.AlwaysOnTop = false
	bb.MaxDistance = 80
	bb.Parent = parent

	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.TextScaled = true
	label.Font = Enum.Font.GothamBold
	label.TextColor3 = Color3.new(1, 1, 1)
	label.TextStrokeTransparency = 0.4
	label.Parent = bb
	return label
end

---------------------------------------------------------------------
-- карта
---------------------------------------------------------------------

local function ensureGround()
	-- если в плейсе уже есть Baseplate то ничего не делаю
	if workspace:FindFirstChild("Baseplate") then
		return
	end
	newPart({
		Name = "Baseplate",
		Size = Vector3.new(600, 2, 600),
		Position = Vector3.new(0, -1, 0),
		Color = Color3.fromRGB(90, 140, 80),
		Material = Enum.Material.Grass,
		Parent = workspace,
	})
end

local function createPlot(index: number, origin: Vector3): Plot
	local model = Instance.new("Model")
	model.Name = "Plot" .. index

	local base = newPart({
		Name = "Base",
		Size = Vector3.new(CONFIG.PLOT_SIZE, 1, CONFIG.PLOT_SIZE),
		Position = origin + Vector3.new(0, 0.5, 0),
		Color = Color3.fromRGB(70, 70, 78),
		Material = Enum.Material.Concrete,
		Parent = model,
	})

	-- табличка с ником владельца, стоит у края плота
	local signPost = newPart({
		Name = "Sign",
		Size = Vector3.new(14, 5, 1),
		Position = origin + Vector3.new(0, 4, -CONFIG.PLOT_SIZE / 2 + 2),
		Color = Color3.fromRGB(40, 40, 45),
		Parent = model,
	})
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Back -- смотрит внутрь плота
	gui.Parent = signPost
	local signLabel = Instance.new("TextLabel")
	signLabel.Size = UDim2.fromScale(1, 1)
	signLabel.BackgroundTransparency = 1
	signLabel.TextScaled = true
	signLabel.Font = Enum.Font.GothamBold
	signLabel.TextColor3 = Color3.new(1, 1, 1)
	signLabel.Text = "Свободно"
	signLabel.Parent = gui

	-- площадки под генераторы, 2 ряда по 3
	local pads: { BasePart } = {}
	for slot = 1, #GENERATORS do
		local col = (slot - 1) % 3
		local row = math.floor((slot - 1) / 3)
		local pad = newPart({
			Name = "Pad" .. slot,
			Size = Vector3.new(8, 0.4, 8),
			Position = origin + Vector3.new((col - 1) * 16, 1.2, row * 16 - 4),
			Color = Color3.fromRGB(60, 200, 90),
			Material = Enum.Material.Neon,
			Transparency = 0.3,
			Parent = model,
		})
		pad:SetAttribute("Slot", slot)
		pads[slot] = pad
	end

	model.PrimaryPart = base
	model.Parent = workspace

	return {
		index = index,
		model = model,
		base = base,
		spawnCFrame = CFrame.new(origin + Vector3.new(0, 4, CONFIG.PLOT_SIZE / 2 - 6)),
		sign = signLabel,
		pads = pads,
		builtModels = {},
		owner = nil,
	}
end

local function buildMap()
	ensureGround()

	-- плоты по кругу вокруг центра, в центре спавн
	local radius = (CONFIG.PLOT_SIZE + CONFIG.PLOT_GAP) * 1.2
	for i = 1, CONFIG.PLOT_COUNT do
		local angle = (i - 1) / CONFIG.PLOT_COUNT * math.pi * 2
		local origin = Vector3.new(math.cos(angle) * radius, 0, math.sin(angle) * radius)
		table.insert(plots, createPlot(i, origin))
	end

	if not workspace:FindFirstChildWhichIsA("SpawnLocation", true) then
		local spawn = Instance.new("SpawnLocation")
		spawn.Size = Vector3.new(10, 1, 10)
		spawn.Position = Vector3.new(0, 1, 0)
		spawn.Anchored = true
		spawn.Neutral = true
		spawn.Duration = 0 -- без силового поля, оно тут не нужно
		spawn.Parent = workspace
	end
end

---------------------------------------------------------------------
-- сохранения
---------------------------------------------------------------------

local function defaultData(): SaveData
	return { cash = CONFIG.START_CASH, gens = {}, version = 1 }
end

-- на случай если в сторе лежит что-то кривое (старый формат, руками правили и т.п.)
local function sanitize(raw: any): SaveData
	local data = defaultData()
	if type(raw) ~= "table" then
		return data
	end
	if type(raw.cash) == "number" and raw.cash == raw.cash then -- проверка на NaN
		data.cash = math.max(0, raw.cash)
	end
	if type(raw.gens) == "table" then
		for k, v in raw.gens do
			local slot = tonumber(k)
			if slot and GENERATORS[slot] and type(v) == "number" then
				data.gens[tostring(slot)] = math.clamp(math.floor(v), 1, CONFIG.MAX_LEVEL)
			end
		end
	end
	return data
end

local function loadData(player: Player): SaveData?
	if not store then
		return nil
	end
	local ds = store :: DataStore
	local key = "player_" .. player.UserId
	for attempt = 1, CONFIG.SAVE_RETRIES do
		local ok, result = pcall(function()
			return ds:GetAsync(key)
		end)
		if ok then
			return sanitize(result)
		end
		warn(("[MoneyGen] load fail %s (try %d): %s"):format(player.Name, attempt, tostring(result)))
		task.wait(1 + attempt)
	end
	return nil
end

local function saveData(player: Player)
	local data = sessionData[player]
	if not data or loadFailed[player] or not store then
		return
	end
	local ds = store :: DataStore
	local key = "player_" .. player.UserId
	for attempt = 1, CONFIG.SAVE_RETRIES do
		local ok, err = pcall(function()
			-- UpdateAsync а не SetAsync, так безопаснее если вдруг два сервера
			ds:UpdateAsync(key, function()
				return data
			end)
		end)
		if ok then
			return
		end
		warn(("[MoneyGen] save fail %s (try %d): %s"):format(player.Name, attempt, tostring(err)))
		task.wait(1)
	end
end

---------------------------------------------------------------------
-- генераторы на плоте
---------------------------------------------------------------------

local updateCashDisplay: (player: Player) -> () -- объявлю ниже, нужна в апгрейде

local function refreshGeneratorLabel(model: Model, def: GeneratorDef, level: number)
	local label = model:FindFirstChild("Info", true) :: TextLabel?
	if label then
		label.Text = ("%s  •  ур. %d\n+%s/сек"):format(def.name, level, formatMoney(getIncome(def, level)))
	end
	local prompt = model:FindFirstChildWhichIsA("ProximityPrompt", true)
	if prompt then
		if level >= CONFIG.MAX_LEVEL then
			prompt.ActionText = "Макс. уровень"
			prompt.Enabled = false
		else
			prompt.ActionText = "Улучшить (" .. formatMoney(getUpgradeCost(def, level)) .. ")"
		end
	end
end

local function tryUpgrade(player: Player, slot: number)
	local plot = playerPlot[player]
	local data = sessionData[player]
	if not plot or not data then
		return
	end
	local key = tostring(slot)
	local level = data.gens[key]
	if not level or level >= CONFIG.MAX_LEVEL then
		return
	end
	local def = GENERATORS[slot]
	local cost = getUpgradeCost(def, level)
	if data.cash < cost then
		return -- TODO: можно звук "не хватает" добавить
	end
	data.cash -= cost
	data.gens[key] = level + 1
	updateCashDisplay(player)

	local model = plot.builtModels[slot]
	if model then
		refreshGeneratorLabel(model, def, level + 1)
	end
end

local function spawnGenerator(plot: Plot, slot: number, level: number)
	local def = GENERATORS[slot]
	local pad = plot.pads[slot]

	local model = Instance.new("Model")
	model.Name = "Gen_" .. slot

	local body = newPart({
		Name = "Body",
		Size = Vector3.new(6, def.height, 6),
		CFrame = pad.CFrame * CFrame.new(0, def.height / 2 + 0.2, 0),
		Color = def.color,
		Material = Enum.Material.SmoothPlastic,
		Parent = model,
	})
	-- светящаяся крышка, чтобы было видно что он "работает"
	newPart({
		Name = "Top",
		Size = Vector3.new(4, 0.6, 4),
		CFrame = body.CFrame * CFrame.new(0, def.height / 2 + 0.3, 0),
		Color = def.color:Lerp(Color3.new(1, 1, 1), 0.4),
		Material = Enum.Material.Neon,
		Parent = model,
	})

	local info = makeBillboard(body, def.height / 2 + 2.5, UDim2.fromOffset(200, 50))
	info.Name = "Info"

	local prompt = Instance.new("ProximityPrompt")
	prompt.ObjectText = def.name
	prompt.HoldDuration = 0
	prompt.MaxActivationDistance = 12
	prompt.RequiresLineOfSight = false
	prompt.Parent = body
	prompt.Triggered:Connect(function(who: Player)
		-- чужие генераторы улучшать нельзя
		if plot.owner == who then
			tryUpgrade(who, slot)
		end
	end)

	model.PrimaryPart = body
	model.Parent = plot.model
	plot.builtModels[slot] = model

	-- площадку прячу, она больше не нужна
	pad.Transparency = 1
	pad.CanTouch = false
	local padLabel = pad:FindFirstChildWhichIsA("BillboardGui")
	if padLabel then
		padLabel.Enabled = false
	end

	refreshGeneratorLabel(model, def, level)
end

-- вернуть плот в исходное состояние (когда владелец вышел)
local function resetPlot(plot: Plot)
	for slot, model in plot.builtModels do
		model:Destroy()
		plot.builtModels[slot] = nil
	end
	for _, pad in plot.pads do
		pad.Transparency = 0.3
		pad.CanTouch = true
		local bb = pad:FindFirstChildWhichIsA("BillboardGui")
		if bb then
			bb.Enabled = true
		end
	end
	plot.owner = nil
	plot.sign.Text = "Свободно"
end

local function tryBuy(player: Player, plot: Plot, slot: number)
	local data = sessionData[player]
	if not data or plot.owner ~= player then
		return
	end
	if data.gens[tostring(slot)] then
		return -- уже куплен
	end
	local def = GENERATORS[slot]
	if data.cash < def.price then
		return
	end
	data.cash -= def.price
	data.gens[tostring(slot)] = 1
	updateCashDisplay(player)
	spawnGenerator(plot, slot, 1)
end

local function setupPads()
	for _, plot in plots do
		for slot, pad in plot.pads do
			local def = GENERATORS[slot]
			local label = makeBillboard(pad, 3, UDim2.fromOffset(180, 50))
			label.Text = ("%s\n%s"):format(def.name, formatMoney(def.price))

			pad.Touched:Connect(function(hit: BasePart)
				local character = hit.Parent
				local player = character and Players:GetPlayerFromCharacter(character)
				if not player then
					return
				end
				local now = os.clock()
				if lastPadTouch[player] and now - lastPadTouch[player] < 0.5 then
					return
				end
				lastPadTouch[player] = now
				tryBuy(player, plot, slot)
			end)
		end
	end
end

---------------------------------------------------------------------
-- игроки
---------------------------------------------------------------------

updateCashDisplay = function(player: Player)
	local data = sessionData[player]
	local stats = player:FindFirstChild("leaderstats")
	local cash = stats and stats:FindFirstChild("Cash") :: StringValue?
	if data and cash then
		cash.Value = formatMoney(data.cash)
	end
end

local function getTotalIncome(data: SaveData): number
	local total = 0
	for key, level in data.gens do
		local def = GENERATORS[tonumber(key) :: number]
		if def then
			total += getIncome(def, level)
		end
	end
	return total
end

local function claimPlot(player: Player): Plot?
	for _, plot in plots do
		if plot.owner == nil then
			plot.owner = player
			plot.sign.Text = player.DisplayName .. "'s plot"
			playerPlot[player] = plot
			return plot
		end
	end
	return nil -- все заняты, по идее не случится если PLOT_COUNT >= макс игроков на сервере
end

local function onCharacterAdded(player: Player, character: Model)
	local plot = playerPlot[player]
	if not plot then
		return
	end
	-- ждём HumanoidRootPart, иначе PivotTo иногда срабатывает до того как персонаж собрался
	character:WaitForChild("HumanoidRootPart", 5)
	task.wait() -- один кадр, иначе спавнлокейшн перебивает позицию
	character:PivotTo(plot.spawnCFrame)
end

local function onPlayerAdded(player: Player)
	-- leaderstats - строка а не число, чтобы показывать 1.5K вместо 1500
	local stats = Instance.new("Folder")
	stats.Name = "leaderstats"
	local cash = Instance.new("StringValue")
	cash.Name = "Cash"
	cash.Value = "..."
	cash.Parent = stats
	local income = Instance.new("StringValue")
	income.Name = "Income"
	income.Value = "$0/s"
	income.Parent = stats
	stats.Parent = player

	local data = loadData(player)
	if not player.Parent then
		return -- вышел пока грузились данные
	end
	if not data then
		-- не смогли загрузить: играть можно но сохранять не будем
		loadFailed[player] = true
		data = defaultData()
		warn("[MoneyGen] " .. player.Name .. " играет без сохранения, DataStore недоступен")
	end
	sessionData[player] = data :: SaveData

	local plot = claimPlot(player)
	if plot then
		for key, level in (data :: SaveData).gens do
			spawnGenerator(plot, tonumber(key) :: number, level)
		end
	end
	updateCashDisplay(player)

	player.CharacterAdded:Connect(function(char)
		onCharacterAdded(player, char)
	end)
	if player.Character then
		task.spawn(onCharacterAdded, player, player.Character)
	end
end

local function onPlayerRemoving(player: Player)
	saveData(player)

	local plot = playerPlot[player]
	if plot then
		resetPlot(plot)
	end
	playerPlot[player] = nil
	sessionData[player] = nil
	loadFailed[player] = nil
	lastPadTouch[player] = nil
end

---------------------------------------------------------------------
-- основные циклы
---------------------------------------------------------------------

local function incomeLoop()
	while true do
		task.wait(1)
		for player, data in sessionData do
			local inc = getTotalIncome(data)
			data.cash += inc
			updateCashDisplay(player)
			local stats = player:FindFirstChild("leaderstats")
			local incomeValue = stats and stats:FindFirstChild("Income") :: StringValue?
			if incomeValue then
				incomeValue.Value = formatMoney(inc) .. "/s"
			end
		end
	end
end

local function autosaveLoop()
	while true do
		task.wait(CONFIG.AUTOSAVE_EVERY)
		for player in sessionData do
			task.spawn(saveData, player)
		end
	end
end

---------------------------------------------------------------------
-- старт
---------------------------------------------------------------------

buildMap()
setupPads()

Players.PlayerAdded:Connect(onPlayerAdded)
Players.PlayerRemoving:Connect(onPlayerRemoving)
-- игроки которые зашли раньше чем скрипт успел подписаться (бывает в студии)
for _, p in Players:GetPlayers() do
	task.spawn(onPlayerAdded, p)
end

task.spawn(incomeLoop)
task.spawn(autosaveLoop)

-- при выключении сервера сохраняем всех, у BindToClose есть ~30 сек
game:BindToClose(function()
	if RunService:IsStudio() then
		-- в студии BindToClose любит висеть, но сейв всё равно хочется проверять
		task.wait(1)
	end
	local pending = 0
	for player in sessionData do
		pending += 1
		task.spawn(function()
			saveData(player)
			pending -= 1
		end)
	end
	local started = os.clock()
	while pending > 0 and os.clock() - started < 25 do
		task.wait(0.1)
	end
end)

print("[MoneyGen] сервер запущен, плотов:", #plots)
