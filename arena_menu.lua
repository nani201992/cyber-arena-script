--[[
    The Arenas - Control Panel
    Project UAI UI LIB interface for arena_clear.lua.

    Exposes every feature of the clear script: floating platforms, threat
    detection, attack priority, shop priority, pickup collection, damage
    blocking and live diagnostics.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer

----------------------------------------------------------------------
-- UI library
----------------------------------------------------------------------

local UI_URL = "https://raw.githubusercontent.com/Project-Ptolemy/ProjectUAI/main/dist/uai-ui.lua"
local ok, source = pcall(function() return game:HttpGet(UI_URL) end)
if not ok or type(source) ~= "string" then
    error("UI library download failed: " .. tostring(source))
end
local chunk, why = loadstring(source, "@uai-ui")
if not chunk then
    error("UI library compilation failed: " .. tostring(why))
end
local UI = chunk()

----------------------------------------------------------------------
-- config + state
----------------------------------------------------------------------

local Config = {
    FloatHeight = 100,
    CornerOffset = 55,
    CornerSwitch = 2.5,
    HazardSwitch = 0.35,
    LaserSwitch = 0.25,
    FireRange = 400,
    PickupRange = 250,
    Tick = 0.05,
    AutoShop = true,
    AutoReroll = true,
    AutoWave = true,
    AutoArena = true,
    BlockPhysical = true,
    CollectCoins = true,
    CollectPickups = true,
    UsePlatforms = true,
    -- item category order (editable from the Shop tab)
    CategoryOrder = {
        "Bombs", "Beacons", "Eyes", "DamageBuffs", "Shots", "Orbits",
        "Rangs", "Chains", "Cooldowns", "Defense", "DamageOverTime", "Heals",
    },
    -- enemy tier order (editable from the Combat tab)
    EnemyOrder = {
        "Support", "Boss", "Hazard", "Normal", "Shielded",
    },
}

----------------------------------------------------------------------
-- stop any previous instance before starting a new one
--
-- Reloading the script otherwise leaves the old Heartbeat loop, platform
-- parts and damage hook running alongside the new one.
----------------------------------------------------------------------

do
    local previous = getgenv and getgenv().__arenaMenuState
    if type(previous) == "table" then
        previous.enabled = false
        previous.running = false
        if previous.connection then
            pcall(function() previous.connection:Disconnect() end)
        end
        if previous.platforms then
            for _, part in pairs(previous.platforms) do
                if part and part.Parent then pcall(function() part:Destroy() end) end
            end
        end
    end
    for _, child in ipairs(workspace:GetChildren()) do
        if child.Name:find("^ArenaClearPlatform") then
            pcall(function() child:Destroy() end)
        end
    end
end

local State = {
    enabled = true,
    running = false,
    blockedContact = 0,
    hits = 0,
    lastError = nil,
    rerolls = 0,
    skippedShops = 0,
    lastPurchase = nil,
    busy = false,
    connection = nil,
    cornerIndex = 1,
    cornerUntil = 0,
    platforms = {},
}

-- Publish the state so a reload can stop this instance cleanly.
if getgenv then getgenv().__arenaMenuState = State end

----------------------------------------------------------------------
-- config persistence
--
-- Saves to a JSON file next to the scripts. Auto-saves whenever a setting
-- changes, and loads on startup so the next run keeps your choices.
----------------------------------------------------------------------

-- Declared here so the save/load helpers can reach them before the UI is built.
local SKIPPED_CATEGORIES = {}
local SKIPPED_ITEMS = {}
local ItemOrder = {}

local CONFIG_PATH = "UAI/files/The Arenas (90659315889859)/config.json"

local function encodeValue(v)
    local t = type(v)
    if t == "number" or t == "boolean" then
        return tostring(v)
    elseif t == "string" then
        return string.format("%q", v)
    elseif t == "table" then
        local isArray = true
        local n = 0
        for k in pairs(v) do
            n = n + 1
            if type(k) ~= "number" then isArray = false break end
        end
        local parts = {}
        if isArray and n > 0 then
            for i = 1, n do parts[#parts + 1] = encodeValue(v[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        else
            local keys = {}
            for k in pairs(v) do keys[#keys + 1] = tostring(k) end
            table.sort(keys)
            for _, k in ipairs(keys) do
                parts[#parts + 1] = string.format("%q", k) .. ":" .. encodeValue(v[k])
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
    end
    return "null"
end

local function saveConfig()
    if not writefile then return false end
    local payload = {
        Config = Config,
        SkippedCategories = SKIPPED_CATEGORIES,
        SkippedItems = SKIPPED_ITEMS,
        ItemOrder = ItemOrder,
    }
    local ok, err = pcall(function()
        writefile(CONFIG_PATH, encodeValue(payload))
    end)
    if not ok then
        State.lastError = "config save failed: " .. tostring(err)
        return false
    end
    State.lastSaved = os.clock()
    return true
end

-- Debounced auto-save so rapid slider drags do not hammer the disk.
local saveQueued = false
local function queueSave()
    if saveQueued then return end
    saveQueued = true
    task.delay(0.5, function()
        saveQueued = false
        saveConfig()
    end)
end

-- Snapshot the config so a periodic watcher can detect changes without
-- touching every control callback.
local function configSignature()
    local parts = {}
    for k, v in pairs(Config) do
        if type(v) == "table" then
            parts[#parts + 1] = k .. "=" .. table.concat(v, ",")
        else
            parts[#parts + 1] = k .. "=" .. tostring(v)
        end
    end
    for k in pairs(SKIPPED_CATEGORIES) do parts[#parts + 1] = "skipcat:" .. k end
    for k in pairs(SKIPPED_ITEMS) do parts[#parts + 1] = "skipitem:" .. k end
    for cat, list in pairs(ItemOrder) do
        parts[#parts + 1] = "order:" .. cat .. "=" .. table.concat(list, ",")
    end
    table.sort(parts)
    return table.concat(parts, "|")
end

local lastSignature = nil
local function watchConfig()
    local sig = configSignature()
    if lastSignature == nil then
        lastSignature = sig
        return
    end
    if sig ~= lastSignature then
        lastSignature = sig
        queueSave()
    end
end

local function loadConfig()
    if not (isfile and isfile(CONFIG_PATH)) then return false end
    local ok, raw = pcall(function() return readfile(CONFIG_PATH) end)
    if not ok or type(raw) ~= "string" or raw == "" then return false end
    local decodeOk, data = pcall(function()
        return game:GetService("HttpService"):JSONDecode(raw)
    end)
    if not decodeOk or type(data) ~= "table" then return false end

    if type(data.Config) == "table" then
        for k, v in pairs(data.Config) do
            Config[k] = v
        end
    end
    if type(data.SkippedCategories) == "table" then
        for k, v in pairs(data.SkippedCategories) do
            if v then SKIPPED_CATEGORIES[k] = true end
        end
    end
    if type(data.SkippedItems) == "table" then
        for k, v in pairs(data.SkippedItems) do
            if v then SKIPPED_ITEMS[k] = true end
        end
    end
    if type(data.ItemOrder) == "table" then
        for cat, list in pairs(data.ItemOrder) do
            if type(list) == "table" then ItemOrder[cat] = list end
        end
    end
    return true
end

----------------------------------------------------------------------
-- enemy data
----------------------------------------------------------------------

local ThreatEnemies, HazardEnemies, SupportEnemies, BossEnemies = {}, {}, {}, {}
local LaserEnemies = {}
do
    local okData, data = pcall(function()
        return require(ReplicatedStorage.Data.Enemies)
    end)
    if okData and type(data) == "table" and data.enemyTypes then
        for name, info in pairs(data.enemyTypes) do
            if type(info) == "table" then
                local at = info.AttackType
                if at == "Ranged" or at == "Hazard" then ThreatEnemies[name] = true end
                if at == "Hazard" then HazardEnemies[name] = true
                elseif at == "Support" then SupportEnemies[name] = true end
                if info.IsBoss then BossEnemies[name] = true end
            end
        end
    end
end
-- melee enemies whose damage-over-time follows the player to any height
for name in pairs({ Pyro = true, Furnace = true, Toxic = true, Burner = true }) do
    ThreatEnemies[name] = true
    HazardEnemies[name] = true
end
-- enemies that fire along a straight line; a random jump breaks their aim
for name in pairs({
    Laser = true, ["Heat Ray"] = true, ["Freeze Ray"] = true, Light = true,
    ["Pointing Laser"] = true, ["Piercing Ray"] = true, ["Cross Beam"] = true,
    ["Mark Beam"] = true, ["Rapid-Fire"] = true, Shotgun = true,
}) do
    LaserEnemies[name] = true
    ThreatEnemies[name] = true
end

----------------------------------------------------------------------
-- helpers
----------------------------------------------------------------------

local function getCharacter()
    local char = LocalPlayer.Character
    if not char then return nil end
    local hum = char:FindFirstChildOfClass("Humanoid")
    local hrp = char:FindFirstChild("HumanoidRootPart")
    if not hum or not hrp or hum.Health <= 0 then return nil end
    return char, hum, hrp
end

local function isShielded(model)
    local tags = model:FindFirstChild("Tags")
    if tags then
        for _, tag in ipairs(tags:GetChildren()) do
            local n = tag.Name:lower()
            if n:find("forcefield") or n:find("shield") then return true end
        end
    end
    return false
end

local function getEnemies()
    local folder = workspace:FindFirstChild("Enemies")
    if not folder then return {} end
    local list = {}
    for _, model in ipairs(folder:GetChildren()) do
        local hum = model:FindFirstChildOfClass("Humanoid")
        local hrp = model:FindFirstChild("HumanoidRootPart")
        if hum and hrp and hum.Health > 0 then
            list[#list + 1] = {
                model = model, hum = hum, hrp = hrp,
                shielded = isShielded(model),
                threat = ThreatEnemies[model.Name] == true,
                hazard = HazardEnemies[model.Name] == true,
                laser = LaserEnemies[model.Name] == true,
                support = SupportEnemies[model.Name] == true,
                boss = BossEnemies[model.Name] == true,
            }
        end
    end
    return list
end

-- Enemy tier from the configurable order. Lower index = killed first.
local function enemyTierName(e)
    if e.support then return "Support" end
    if e.boss and not e.shielded then return "Boss" end
    if e.hazard then return "Hazard" end
    if not e.shielded then return "Normal" end
    return "Shielded"
end

local function targetTier(e)
    local name = enemyTierName(e)
    for i, tierName in ipairs(Config.EnemyOrder) do
        if tierName == name then return i end
    end
    return #Config.EnemyOrder + 1
end

local function pickTarget(origin)
    local best, bestTier, bestDist = nil, math.huge, math.huge
    for _, e in ipairs(getEnemies()) do
        local tier = targetTier(e)
        local dist = (e.hrp.Position - origin).Magnitude
        if tier < bestTier or (tier == bestTier and dist < bestDist) then
            best, bestTier, bestDist = e, tier, dist
        end
    end
    return best
end

local function getMyProjectiles()
    local folder = ReplicatedStorage:FindFirstChild("ServerProjectiles")
    if not folder then return {} end
    local list = {}
    for _, part in ipairs(folder:GetChildren()) do
        local onTouch = part:FindFirstChild("OnTouch")
        local creator = part:FindFirstChild("ProjCreator")
        if onTouch and creator and creator.Value == LocalPlayer then
            list[#list + 1] = part
        end
    end
    return list
end

local function getArenaCentre()
    local env = workspace:FindFirstChild("Environment")
    local floor = env and env:FindFirstChild("Floor")
    local base = floor and floor:FindFirstChild("Baseplate")
    if base then
        return Vector3.new(base.Position.X, base.Position.Y + base.Size.Y / 2, base.Position.Z)
    end
    return Vector3.new(0, 0, 0)
end

local function getArenaRadius()
    local env = workspace:FindFirstChild("Environment")
    local floor = env and env:FindFirstChild("Floor")
    local base = floor and floor:FindFirstChild("Baseplate")
    if base then
        return math.min(base.Size.X, base.Size.Z) / 2 - 10
    end
    return 70
end

local function buildPlatforms()
    local centre = getArenaCentre()
    local r = math.min(Config.CornerOffset, getArenaRadius())
    local spots = {
        Vector3.new(0, 0, 0),
        Vector3.new(r, 0, r),
        Vector3.new(-r, 0, r),
        Vector3.new(-r, 0, -r),
        Vector3.new(r, 0, -r),
    }
    for i, spot in ipairs(spots) do
        local existing = State.platforms[i]
        local target = centre + spot + Vector3.new(0, Config.FloatHeight, 0)
        if existing and existing.Parent then
            existing.CFrame = CFrame.new(target)
            existing.CanCollide = true
        else
            local part = Instance.new("Part")
            part.Name = "ArenaClearPlatform" .. i
            -- Solid and wide enough to stand on: the character rests on the
            -- surface instead of being anchored in mid-air.
            part.Size = Vector3.new(14, 2, 14)
            part.Transparency = 1
            part.CanCollide = true
            part.CanQuery = false
            part.CanTouch = false
            part.Anchored = true
            part.CFrame = CFrame.new(target)
            part.Parent = workspace
            State.platforms[i] = part
        end
    end
end

local function destroyPlatforms()
    -- Destroy every platform part by name, not just this instance's handles.
    -- Repeated script restarts otherwise leak parts and connections.
    for _, part in pairs(State.platforms) do
        if part and part.Parent then part:Destroy() end
    end
    State.platforms = {}
    for _, child in ipairs(workspace:GetChildren()) do
        if child.Name:find("^ArenaClearPlatform") then
            child:Destroy()
        end
    end
end

local function platformPosition(index)
    local part = State.platforms[((index - 1) % #State.platforms) + 1]
    if part and part.Parent then
        -- Stand on the surface, not inside it.
        return part.Position + Vector3.new(0, part.Size.Y / 2 + 3, 0)
    end
    return getArenaCentre() + Vector3.new(0, Config.FloatHeight, 0)
end

-- Place the character on top of a platform and let physics hold it there.
-- Standing on a real surface keeps the Humanoid in Running state, which is
-- far more stable than anchoring it in mid-air.
local function standOnPlatform(hrp, index)
    local _, hum = getCharacter()
    if hum then
        if hum.PlatformStand then hum.PlatformStand = false end
    end
    if hrp.Anchored then hrp.Anchored = false end
    hrp.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
    hrp.AssemblyAngularVelocity = Vector3.new(0, 0, 0)
    hrp.CFrame = CFrame.new(platformPosition(index))
end

local function farthestPlatform(enemies, currentIndex)
    local threats = {}
    for _, e in ipairs(enemies) do
        if e.threat or e.boss then threats[#threats + 1] = e.hrp.Position end
    end
    if #threats == 0 then
        local n = currentIndex
        while n == currentIndex do n = math.random(1, #State.platforms) end
        return n
    end
    local bestIndex, bestScore = nil, -math.huge
    for i = 1, #State.platforms do
        local part = State.platforms[i]
        if part and part.Parent then
            local pos = part.Position
            local nearest = math.huge
            for _, tPos in ipairs(threats) do
                local d = (Vector3.new(pos.X, 0, pos.Z) - Vector3.new(tPos.X, 0, tPos.Z)).Magnitude
                if d < nearest then nearest = d end
            end
            if i == currentIndex then nearest = nearest - 60 end
            if nearest > bestScore then bestIndex, bestScore = i, nearest end
        end
    end
    return bestIndex or currentIndex
end

-- Idle position: stand on the centre platform rather than anchoring in air.
local function holdFloat(hrp)
    if #State.platforms > 0 then
        standOnPlatform(hrp, 1)
        return
    end
    local centre = getArenaCentre()
    local target = centre + Vector3.new(0, Config.FloatHeight, 0)
    local _, hum = getCharacter()
    if hum and not hum.PlatformStand then hum.PlatformStand = true end
    if not hrp.Anchored then hrp.Anchored = true end
    hrp.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
    hrp.AssemblyAngularVelocity = Vector3.new(0, 0, 0)
    if (hrp.Position - target).Magnitude > 1 then hrp.CFrame = CFrame.new(target) end
end

local function equipSlingshot()
    local char, hum = getCharacter()
    if not char then return nil end
    local tool = char:FindFirstChild("ClassicSlingshot")
    if not tool then
        tool = LocalPlayer.Backpack:FindFirstChild("ClassicSlingshot")
        if tool then
            pcall(function() hum:EquipTool(tool) end)
            task.wait(0.1)
            tool = char:FindFirstChild("ClassicSlingshot")
        end
    end
    return tool
end

local function fireAt(target)
    ReplicatedStorage.RemoteEvents.Tools.ActivateTool:FireServer()
    local fired = 0
    for _, proj in ipairs(getMyProjectiles()) do
        local onTouch = proj:FindFirstChild("OnTouch")
        if onTouch then
            pcall(function()
                onTouch:FireServer(target.hrp, { position = target.hrp.Position })
            end)
            fired = fired + 1
        end
    end
    State.hits = State.hits + fired
end

local function triggerPlate(plate)
    if not plate then return false end
    local base = plate:FindFirstChild("BasePart")
    local att = base and base:FindFirstChild("ProximityAttachment")
    local prompt = att and att:FindFirstChildOfClass("ProximityPrompt")
    if not prompt then return false end
    local _, hum, hrp = getCharacter()
    if not hrp then return false end

    -- Pause the movement loop so it does not yank us back to the platform
    -- before the prompt fires.
    State.busy = true
    if hum then hum.PlatformStand = false end
    hrp.Anchored = false
    hrp.CFrame = CFrame.new(plate:GetPivot().Position + Vector3.new(0, 3, 0))
    task.wait(0.25)

    local okPrompt = pcall(function() fireproximityprompt(prompt) end)
    task.wait(0.15)

    State.busy = false
    return okPrompt
end

----------------------------------------------------------------------
-- shop priority (categorised)
----------------------------------------------------------------------

local ITEM_CATEGORIES = {
    Shots = {
        ["Aiming Shots"] = 200, ["Vaulting Shots"] = 200, ["Quick Shots"] = 100,
        ["Scatter Shots"] = 120, ["Spiral Shots"] = 125, ["Radial Shots"] = 80,
        ["Cross Beam"] = 90, ["Magic Missile"] = 130, ["Ice Cream"] = 110,
        ["Rainbow Shots"] = 100, ["Piercing Ray"] = 90, ["Pointing Laser"] = 90,
        ["Mark Beam"] = 80, ["Inverse Shots"] = 80, ["Slime Balls"] = 110,
        ["Poison Daggers"] = 110, ["Charged Daggers"] = 120, ["Lightning Rod"] = 200,
    },
    Beacons = {
        ["Core Beacon"] = 500, ["Moon Beacon"] = 200, ["Fang Beacon"] = 130,
        ["Health Beacon"] = 140,
    },
    Bombs = {
        ["Time Bomb"] = 3000, ["Gold Bombs"] = 600, ["Fireworks"] = 400,
        ["Ice Bombs"] = 300, ["Fuse Bombs"] = 200, ["Heat Bombs"] = 200,
    },
    Rangs = {
        ["Boomerang"] = 140, ["Far Rangs"] = 130, ["Angry Rangs"] = 100,
    },
    Chains = {
        ["Arc Chain"] = 90, ["Hex Chain"] = 85, ["Zap Chain"] = 85,
    },
    Orbits = {
        ["Green Jewel"] = 150, ["Yellow Star"] = 125, ["Blue Moon"] = 90,
        ["Pink Heart"] = 70, ["Sawblades"] = 90, ["Purple Crystal"] = 90,
        ["Golden Ring"] = 80, ["Sinister V."] = 80,
    },
    Eyes = {
        ["Crimson Catseye"] = 500, ["Emerald Eye"] = 140, ["Sapphire Eye"] = 140,
        ["Violet Eye"] = 140, ["Ruby Eye"] = 130, ["Topaz Eye"] = 120,
    },
    DamageBuffs = {
        ["Gunslinger Core"] = 400, ["Blademaster Core"] = 400, ["Botanist Core"] = 400,
        ["Doppelganger Core"] = 380, ["Overseer Core"] = 300, ["Necromancer Core"] = 280,
        ["Negative Core"] = 260, ["Viper Core"] = 240, ["Patron Core"] = 220,
        ["Bloxiade"] = 300, ["Cowboy Hat"] = 280, ["Battery Pack"] = 270,
        ["Astronaut Helmet"] = 260, ["Fruit Punch"] = 240, ["Green Bling"] = 230,
        ["Eyepatch"] = 220, ["Lemonade"] = 200, ["Orange Juice"] = 190,
        ["Adurite Crown"] = 180, ["Black Iron Crown"] = 180, ["Bluesteel Crown"] = 180,
        ["Wanwood Crown"] = 170, ["Backwards Cap"] = 160, ["Steampunk Goggles"] = 150,
        ["Rock Candy"] = 180, ["Thinking Cap"] = 160, ["Victory Headband"] = 150,
    },
    Cooldowns = {
        ["Green Sidewinder"] = 260, ["Gold Ollie"] = 240, ["Bloxxer Cap"] = 220,
        ["Evil Duck"] = 200, ["Purple Indy"] = 150, ["RBX Skater"] = 140,
        ["Red Grind"] = 140, ["Rubber Duck"] = 130,
    },
    Defense = {
        ["Cheat Death"] = 350, ["Gold Shield"] = 180, ["Iron Shield"] = 150,
        ["Bronze Shield"] = 120, ["Swiss Roll"] = 110,
    },
    Heals = {
        ["First Aid"] = 150, ["Health Beacon"] = 140, ["Fang Beacon"] = 130,
        ["Pink Heart"] = 70, ["Cotton Candy"] = 90, ["Sushi Roll"] = 80,
        ["Waffle"] = 70, ["Pancakes"] = 70, ["Pizza"] = 70, ["S'mores"] = 70,
        ["Chocolate Milk"] = 60, ["Milkshake"] = 60, ["Cheezburger"] = 60,
        ["Ramen Bowl"] = 60, ["Taco"] = 60, ["Honeycomb"] = 60,
    },
    DamageOverTime = {
        ["Candle"] = 200, ["Torch"] = 150, ["Sinister S."] = 140,
        ["Sinister P."] = 130, ["Sinister F."] = 120, ["Toxic Goggles"] = 60,
    },
}

local ITEM_LOOKUP = {}
for category, items in pairs(ITEM_CATEGORIES) do
    for name, weight in pairs(items) do
        ITEM_LOOKUP[name] = { category = category, weight = weight }
    end
end

-- Per-category item order, filled in by the Shop tab. Declared here so
-- scoreItem can read it before the UI is built.
-- Categories the shop should prefer, in order.
local CATEGORY_PRIORITY = {
    "Bombs", "Beacons", "Eyes", "DamageBuffs", "Shots", "Orbits",
    "Rangs", "Chains", "Cooldowns", "Defense", "DamageOverTime", "Heals",
}

-- Categories and items the player has switched off are declared near the top
-- so config load/save can reach them.

local function isCategorySkipped(name)
    local entry = ITEM_LOOKUP[name]
    if not entry then return false end
    return SKIPPED_CATEGORIES[entry.category] == true
end

local function isItemSkipped(name)
    return SKIPPED_ITEMS[name] == true
end

local function scoreItem(name, cost)
    local entry = ITEM_LOOKUP[name]
    if not entry then return -cost end
    -- skipped items and skipped categories score below everything
    if SKIPPED_ITEMS[name] then return -math.huge end
    if SKIPPED_CATEGORIES[entry.category] then return -math.huge end
    -- category rank from the configurable order (earlier = better)
    local rank = #Config.CategoryOrder + 1
    for i, cat in ipairs(Config.CategoryOrder) do
        if cat == entry.category then rank = i break end
    end
    -- item rank inside its category (earlier = better), if the UI set one
    local inner = 999
    local order = ItemOrder and ItemOrder[entry.category]
    if order then
        for i, n in ipairs(order) do
            if n == name then inner = i break end
        end
    end
    -- category dominates, then the item's position inside it, then raw weight
    return (100 - rank) * 1000000 + (1000 - inner) * 10000 + entry.weight * 10 - cost
end

-- Reroll plate kinds the shop can offer, with the remote argument each uses.
local REROLL_KINDS = {
    FreeReroll = "Free",
    RedReroll = "Red",
    PurpleReroll = "Purple",
    GoldReroll = "Gold",
    BlackReroll = "Black",
    PurchasableReroll = "Gold_Gumball",
}

local function findRerollPlate(objects, budget)
    local free, paid
    for _, plate in ipairs(objects:GetChildren()) do
        local plateType = plate:FindFirstChild("PlateType")
        if plateType then
            local kind = REROLL_KINDS[plateType.Value]
            if kind then
                local cost = plate:FindFirstChild("Cost")
                local price = cost and cost.Value or 0
                if kind == "Free" then
                    free = { kind = kind, plate = plate }
                elseif price <= budget and not paid then
                    paid = { kind = kind, plate = plate, cost = price }
                end
            end
        end
    end
    return free or paid
end

local function buyBestAffordable()
    local objects = workspace:FindFirstChild("Objects")
    if not objects then return end
    local stats = LocalPlayer:FindFirstChild("leaderstats")
    local coins = stats and stats:FindFirstChild("Coins")
    local budget = coins and coins.Value or 0

    local pg = LocalPlayer:FindFirstChild("PlayerGui")
    local hud = pg and pg:FindFirstChild("MainHUD")
    local frame = hud and hud:FindFirstChild("Frame")
    local shopFrame = frame and frame:FindFirstChild("ShopFrame")
    local buyButton = shopFrame and shopFrame:FindFirstChild("BuyButton")
    local isFree = buyButton and buyButton.Text == "TAKE"

    local plates = {}
    local index = 0
    for _, plate in ipairs(objects:GetChildren()) do
        if plate.Name == "ItemPlate" then
            index = index + 1
            local name = plate:FindFirstChild("ItemName")
            local cost = plate:FindFirstChild("Cost")
            if name then
                plates[#plates + 1] = {
                    name = name.Value,
                    cost = cost and cost.Value or 0,
                    index = index,
                    score = scoreItem(name.Value, cost and cost.Value or 0),
                }
            end
        end
    end

    if #plates == 0 then return end

    local best
    local wanted = false
    for _, p in ipairs(plates) do
        local affordable = isFree or p.cost <= budget
        if affordable and (not best or p.score > best.score) then best = p end
        if ITEM_LOOKUP[p.name] and not isCategorySkipped(p.name) then wanted = true end
    end

    -- Free shops always take something; there is no reroll.
    if isFree then
        if best then
            ReplicatedStorage.RemoteEvents.UI.PurchaseShopItem:FireServer({
                itemName = best.name, plateIndex = best.index, isFree = true, isVirus = false,
            })
            State.lastPurchase = best.name
        end
        return
    end

    if best and wanted then
        ReplicatedStorage.RemoteEvents.UI.PurchaseShopItem:FireServer({
            itemName = best.name, plateIndex = best.index, isFree = false, isVirus = false,
        })
        State.lastPurchase = best.name
        return
    end

    if Config.AutoReroll then
        local reroll = findRerollPlate(objects, budget)
        if reroll then
            ReplicatedStorage.RemoteEvents.UI.RerollShop:FireServer(reroll.kind)
            State.rerolls = State.rerolls + 1
            task.wait(0.6)
            return
        end
    end

    -- No rerolls left and nothing wanted: skip and keep the coins.
    State.skippedShops = State.skippedShops + 1
end

----------------------------------------------------------------------
-- pickups
----------------------------------------------------------------------

local function getPickups()
    local objects = workspace:FindFirstChild("Objects")
    if not objects then return {} end
    local list = {}
    for _, model in ipairs(objects:GetChildren()) do
        local n = model.Name
        local isCoin = n:find("Coin") ~= nil
        local isHealth = n == "HealthPickup"
        if (isCoin and Config.CollectCoins) or isHealth then
            local handle = model:FindFirstChild("Handle") or model.PrimaryPart
            if handle then
                list[#list + 1] = { model = model, handle = handle, kind = isCoin and "coin" or "health" }
            end
        end
    end
    return list
end

local function collectPickup(pickup, hrp)
    local _, hum = getCharacter()
    if hum then hum.PlatformStand = false end
    hrp.Anchored = false
    hrp.CFrame = CFrame.new(pickup.handle.Position + Vector3.new(0, 3, 0))
    task.wait(0.12)
    hrp.Anchored = true
    holdFloat(hrp)
end

local function pickNextArena()
    local pg = LocalPlayer:FindFirstChild("PlayerGui")
    local transition = pg and pg:FindFirstChild("ArenaTransition")
    local container = transition and transition:FindFirstChild("ArenaPickerContainer")
    if not container or not container.Visible then return false end
    local index = 0
    for _, card in ipairs(container:GetChildren()) do
        if card:IsA("GuiObject") then
            index = index + 1
            local button = card:FindFirstChildWhichIsA("TextButton", true)
                or card:FindFirstChildWhichIsA("ImageButton", true)
            local completed = card:FindFirstChild("CompletedText", true)
            if button and button.Visible and not (completed and completed.Visible) then
                ReplicatedStorage.RemoteEvents.ArenaPicker.VoteForArena:FireServer(index)
                return true
            end
        end
    end
    return false
end

----------------------------------------------------------------------
-- damage blocker + camera
----------------------------------------------------------------------

local function installPhysicalBlocker()
    local mt = getrawmetatable(game)
    local oldNamecall = mt.__namecall
    setreadonly(mt, false)
    mt.__namecall = newcclosure(function(self, ...)
        if getnamecallmethod() == "FireServer"
            and typeof(self) == "Instance"
            and self.Name == "ContactDamage" then
            State.blockedContact = State.blockedContact + 1
            return nil
        end
        return oldNamecall(self, ...)
    end)
    setreadonly(mt, true)
end

local function unlockCamera()
    local forcer = LocalPlayer:FindFirstChild("PlayerScripts")
    forcer = forcer and forcer:FindFirstChild("CameraForcer")
    if forcer then pcall(function() forcer.Disabled = true end) end
    local events = ReplicatedStorage:FindFirstChild("RemoteEvents")
    events = events and events:FindFirstChild("Camera")
    if not events then return end
    for _, name in ipairs({ "LookAtPosition", "LookAtPart" }) do
        local remote = events:FindFirstChild(name)
        if remote then
            local okC, conns = pcall(getconnections, remote.OnClientEvent)
            if okC and conns then
                for _, conn in ipairs(conns) do
                    if conn.Disable then pcall(function() conn:Disable() end) end
                end
            end
        end
    end
    local cam = workspace.CurrentCamera
    if cam then cam.CameraType = Enum.CameraType.Custom end
end

----------------------------------------------------------------------
-- main loop
----------------------------------------------------------------------

local function tick()
    if not State.enabled then return end
    -- A plate interaction is in progress; leave the character where it is.
    if State.busy then return end
    local char, hum, hrp = getCharacter()
    if not char then return end

    local objects = workspace:FindFirstChild("Objects")
    local inLobby = objects and objects:FindFirstChild("StartGamePlate") ~= nil
    if inLobby then
        if hum.PlatformStand then hum.PlatformStand = false end
        if hrp.Anchored then hrp.Anchored = false end
        -- Start a run when the loop is enabled.
        if Config.AutoWave then
            local startPlate = objects:FindFirstChild("StartGamePlate")
            if startPlate then triggerPlate(startPlate) end
        end
        return
    end

    local enemies = getEnemies()
    local threatAlive, hazardAlive, laserAlive = false, false, false
    for _, e in ipairs(enemies) do
        if e.threat or e.boss then threatAlive = true end
        if e.hazard or e.boss then hazardAlive = true end
        if e.laser then laserAlive = true end
    end

    if threatAlive and Config.UsePlatforms then
        if os.clock() >= State.cornerUntil then
            if laserAlive then
                -- Lasers fire along a line, so a random jump breaks the aim.
                local nextIndex = State.cornerIndex
                while nextIndex == State.cornerIndex do
                    nextIndex = math.random(1, #State.platforms)
                end
                State.cornerIndex = nextIndex
                State.cornerUntil = os.clock() + Config.LaserSwitch
            else
                State.cornerIndex = farthestPlatform(enemies, State.cornerIndex)
                State.cornerUntil = os.clock() + (hazardAlive and Config.HazardSwitch or Config.CornerSwitch)
            end
        end
        standOnPlatform(hrp, State.cornerIndex)
    else
        holdFloat(hrp)
    end

    if Config.CollectCoins then
        local coins = {}
        for _, p in ipairs(getPickups()) do
            if p.kind == "coin" then coins[#coins + 1] = p end
        end
        if #coins > 0 then
            local best, bestDist = nil, math.huge
            for _, p in ipairs(coins) do
                local d = (p.handle.Position - hrp.Position).Magnitude
                if d < bestDist then best, bestDist = p, d end
            end
            if best then collectPickup(best, hrp) return end
        end
    end

    if Config.CollectPickups and not threatAlive then
        local best, bestDist = nil, math.huge
        for _, p in ipairs(getPickups()) do
            local d = (p.handle.Position - hrp.Position).Magnitude
            if d < bestDist and d <= Config.PickupRange then best, bestDist = p, d end
        end
        if best then collectPickup(best, hrp) return end
    end

    if #enemies > 0 then
        equipSlingshot()
        local target = pickTarget(hrp.Position)
        if target and (target.hrp.Position - hrp.Position).Magnitude <= Config.FireRange then
            fireAt(target)
        end
        return
    end

    if not objects then return end
    if Config.AutoShop and objects:FindFirstChild("ItemPlate") then buyBestAffordable() end
    if Config.AutoArena and pickNextArena() then return end
    if Config.AutoWave then
        local nextWave = objects:FindFirstChild("NextWavePlate")
        if nextWave then triggerPlate(nextWave)
        else
            local startWave = objects:FindFirstChild("StartWavePlate")
            if startWave then triggerPlate(startWave) end
        end
    end
end

local function startLoop()
    if State.running then return end
    State.running = true
    local accum = 0
    State.connection = RunService.Heartbeat:Connect(function(dt)
        if not State.running then return end
        accum = accum + dt
        if accum < Config.Tick then return end
        accum = 0
        local okTick, err = pcall(tick)
        if not okTick then State.lastError = tostring(err) end
    end)
end

local function stopLoop()
    State.running = false
    if State.connection then
        State.connection:Disconnect()
        State.connection = nil
    end
    local _, hum, hrp = getCharacter()
    if hum then hum.PlatformStand = false end
    if hrp then hrp.Anchored = false end
    destroyPlatforms()
end

----------------------------------------------------------------------
-- window
----------------------------------------------------------------------

local window = UI:CreateWindow({
    Id = "the-arenas-panel",
    Title = "The Arenas",
    Subtitle = "Arena control panel",
    Width = 760,
    Height = 600,
})

local combatTab = window:Tab({ Id = "combat", Title = "Combat" })
local protectTab = window:Tab({ Id = "protect", Title = "Protection" })
local autoTab = window:Tab({ Id = "auto", Title = "Automation" })
local shopTab = window:Tab({ Id = "shop", Title = "Shop" })
local diagTab = window:Tab({ Id = "diag", Title = "Diagnostics" })

-- Combat ------------------------------------------------------------

local combatSection = combatTab:Section({ Title = "Attack" })

combatSection:Toggle({
    Id = "run-toggle",
    Text = "Run the clear loop",
    Description = "Floats, attacks, collects and advances automatically.",
    Default = false,
    Callback = function(enabled)
        State.enabled = enabled
        if enabled then
            buildPlatforms()
            startLoop()
            window:Notify({ Title = "Started", Content = "Clear loop running.", Kind = "Success" })
        else
            stopLoop()
            window:Notify({ Title = "Stopped", Kind = "Secondary" })
        end
    end,
})

combatSection:Slider({
    Id = "float-height",
    Text = "Float height",
    Description = "Studs above the arena centre.",
    Min = 40, Max = 300, Step = 5, Default = Config.FloatHeight, Suffix = " studs",
    Callback = function(v) Config.FloatHeight = v buildPlatforms() end,
})

combatSection:Slider({
    Id = "fire-range",
    Text = "Fire range",
    Description = "Only shoot enemies within this distance.",
    Min = 50, Max = 600, Step = 10, Default = Config.FireRange, Suffix = " studs",
    Callback = function(v) Config.FireRange = v end,
})

combatSection:Toggle({
    Id = "use-platforms",
    Text = "Use floating platforms",
    Description = "Teleport between 5 platforms, farthest from threats.",
    Default = true,
    Callback = function(v) Config.UsePlatforms = v end,
})

-- Enemy priority ----------------------------------------------------

local prioritySection = combatTab:Section({
    Title = "Enemy priority",
    Description = "Drag order matters: the first entry is killed first.",
})

local ENEMY_TIERS = { "Support", "Boss", "Hazard", "Normal", "Shielded" }

local function refreshEnemyOrder()
    local items = {}
    for i, tier in ipairs(Config.EnemyOrder) do
        items[#items + 1] = { Id = tier, Text = i .. ". " .. tier }
    end
    local list = window:Get("enemy-order")
    if list then list:SetItems(items, true) end
end

-- Replace the order in place so every closure keeps seeing the same table.
local function setEnemyOrder(names)
    local order = Config.EnemyOrder
    for i = #order, 1, -1 do order[i] = nil end
    for i, name in ipairs(names) do order[i] = name end
end

prioritySection:ItemList({
    Id = "enemy-order",
    Text = "Kill order",
    Description = "Select an entry, then use the arrows to move it.",
    Items = (function()
        local items = {}
        for i, tier in ipairs(Config.EnemyOrder) do
            items[#items + 1] = { Id = tier, Text = i .. ". " .. tier }
        end
        return items
    end)(),
    PageSize = 5,
    Searchable = false,
})

local function moveEnemy(delta)
    local list = window:Get("enemy-order")
    if not list then return end
    local selected = list:Get()
    if not selected or selected == "" then
        window:Notify({ Title = "Select an entry first", Kind = "Warning" })
        return
    end
    local order = Config.EnemyOrder
    local idx
    for i, name in ipairs(order) do if name == selected then idx = i break end end
    if not idx then return end
    local target = idx + delta
    if target < 1 or target > #order then return end
    order[idx], order[target] = order[target], order[idx]
    refreshEnemyOrder()
    list:Set(selected, true)
end

prioritySection:ActionGroup({
    Id = "enemy-order-actions",
    Actions = {
        { Id = "up", Text = "Move up", Callback = function() moveEnemy(-1) end },
        { Id = "down", Text = "Move down", Callback = function() moveEnemy(1) end },
        { Id = "reset", Text = "Reset", Callback = function()
            Config.EnemyOrder = { "Support", "Boss", "Hazard", "Normal", "Shielded" }
            refreshEnemyOrder()
        end },
    },
})

-- Protection --------------------------------------------------------

local protectSection = protectTab:Section({ Title = "Damage blocking" })

protectSection:Callout({
    Id = "protect-note",
    Kind = "Info",
    Text = "What can be blocked",
    Content = "Contact damage is dropped before it is sent. Ranged and Hazard damage "
        .. "is engine-native and cannot be blocked, so the loop floats and moves instead.",
})

protectSection:Toggle({
    Id = "block-physical",
    Text = "Block contact damage",
    Description = "Drops outgoing ContactDamage reports.",
    Default = true,
    Callback = function(v)
        Config.BlockPhysical = v
        if v then
            installPhysicalBlocker()
            window:Notify({ Title = "Contact blocking on", Kind = "Success" })
        else
            window:Notify({ Title = "Contact blocking off", Content = "Rejoin to fully restore.", Kind = "Warning" })
        end
    end,
})

local platformSection = protectTab:Section({ Title = "Platform movement" })

platformSection:Slider({
    Id = "corner-offset",
    Text = "Platform spread",
    Description = "Studs from arena centre for the corner platforms.",
    Min = 20, Max = 80, Step = 5, Default = Config.CornerOffset, Suffix = " studs",
    Callback = function(v) Config.CornerOffset = v buildPlatforms() end,
})

platformSection:Slider({
    Id = "corner-switch",
    Text = "Ranged switch interval",
    Description = "Seconds between platform moves for Ranged enemies.",
    Min = 0.5, Max = 5, Step = 0.5, Default = Config.CornerSwitch, Suffix = "s",
    Callback = function(v) Config.CornerSwitch = v end,
})

platformSection:Slider({
    Id = "hazard-switch",
    Text = "Hazard switch interval",
    Description = "Seconds between platform moves for Hazard enemies.",
    Min = 0.1, Max = 2, Step = 0.05, Default = Config.HazardSwitch, Suffix = "s",
    Callback = function(v) Config.HazardSwitch = v end,
})

platformSection:Slider({
    Id = "laser-switch",
    Text = "Laser switch interval",
    Description = "Seconds between random platform jumps when laser enemies are alive.",
    Min = 0.1, Max = 2, Step = 0.05, Default = Config.LaserSwitch, Suffix = "s",
    Callback = function(v) Config.LaserSwitch = v end,
})

-- Automation --------------------------------------------------------

local autoSection = autoTab:Section({ Title = "Progression" })

autoSection:Toggle({
    Id = "auto-wave",
    Text = "Auto-start waves",
    Default = true,
    Callback = function(v) Config.AutoWave = v end,
})

autoSection:Toggle({
    Id = "auto-shop",
    Text = "Auto-buy shop items",
    Description = "Picks the highest-damage item affordable.",
    Default = true,
    Callback = function(v) Config.AutoShop = v end,
})

autoSection:Toggle({
    Id = "auto-arena",
    Text = "Auto-pick next arena",
    Default = true,
    Callback = function(v) Config.AutoArena = v end,
})

local pickupSection = autoTab:Section({ Title = "Pickups" })

pickupSection:Toggle({
    Id = "collect-coins",
    Text = "Collect challenge coins",
    Description = "Dives for coins during Collection challenges.",
    Default = true,
    Callback = function(v) Config.CollectCoins = v end,
})

pickupSection:Toggle({
    Id = "collect-pickups",
    Text = "Collect health pickups",
    Description = "Dives for health when no threat is alive.",
    Default = true,
    Callback = function(v) Config.CollectPickups = v end,
})

pickupSection:Slider({
    Id = "pickup-range",
    Text = "Pickup range",
    Min = 50, Max = 400, Step = 10, Default = Config.PickupRange, Suffix = " studs",
    Callback = function(v) Config.PickupRange = v end,
})

-- Shop --------------------------------------------------------------

local shopSection = shopTab:Section({ Title = "Item categories" })

shopSection:Callout({
    Id = "shop-note",
    Kind = "Info",
    Text = "How items are chosen",
    Content = "Items are grouped by type and scored by damage per second. "
        .. "Bombs and beacons score highest, then eyes and damage buffs, then shots. "
        .. "Heals and defense come last because the loop avoids damage instead.",
})

local categoryRows = {}
for _, cat in ipairs(CATEGORY_PRIORITY) do
    local items = ITEM_CATEGORIES[cat]
    local names = {}
    for name in pairs(items) do names[#names + 1] = name end
    table.sort(names)
    categoryRows[#categoryRows + 1] = { Key = cat, Value = tostring(#names) .. " items" }
end

shopSection:KeyValue({
    Id = "shop-categories",
    Items = categoryRows,
})

local shopDetail = shopTab:Section({ Title = "Item priority", Collapsible = true, Collapsed = true })

shopDetail:Label({
    Id = "item-priority-note",
    Text = "Per-category order",
    Description = "Each category below has its own list. Select an item, then move it up or down.",
})

-- Per-category item order. Each category gets its own collapsible section with
-- an ItemList and move controls, so items inside a category can be reordered.
for cat, items in pairs(ITEM_CATEGORIES) do
    local names = {}
    for name in pairs(items) do names[#names + 1] = name end
    table.sort(names, function(a, b) return items[a] > items[b] end)
    ItemOrder[cat] = names
end

local function refreshItemList(cat)
    local list = window:Get("items-" .. cat)
    if not list then return end
    local items = {}
    for i, name in ipairs(ItemOrder[cat]) do
        items[#items + 1] = { Id = name, Text = i .. ". " .. name }
    end
    list:SetItems(items, true)
end

local function moveItem(cat, delta)
    local list = window:Get("items-" .. cat)
    if not list then return end
    local selected = list:Get()
    if not selected or selected == "" then
        window:Notify({ Title = "Select an item first", Kind = "Warning" })
        return
    end
    local order = ItemOrder[cat]
    local idx
    for i, name in ipairs(order) do if name == selected then idx = i break end end
    if not idx then return end
    local target = idx + delta
    if target < 1 or target > #order then return end
    order[idx], order[target] = order[target], order[idx]
    refreshItemList(cat)
    list:Set(selected, true)
end

for _, cat in ipairs(CATEGORY_PRIORITY) do
    local catSection = shopTab:Section({
        Title = cat .. " (" .. #ItemOrder[cat] .. ")",
        Collapsible = true,
        Collapsed = true,
    })

    catSection:Toggle({
        Id = "skip-" .. cat,
        Text = "Skip this category",
        Description = "Never buy items from " .. cat .. ".",
        Default = false,
        Callback = function(v)
            SKIPPED_CATEGORIES[cat] = v or nil
        end,
    })

    -- Per-item skip toggles, one per item in this category.
    for _, itemName in ipairs(ItemOrder[cat]) do
        catSection:Toggle({
            Id = "skipitem-" .. cat .. "-" .. itemName,
            Text = "Skip " .. itemName,
            Description = "Never buy " .. itemName .. ".",
            Default = false,
            Callback = function(v)
                SKIPPED_ITEMS[itemName] = v or nil
            end,
        })
    end

    catSection:ItemList({
        Id = "items-" .. cat,
        Text = "Order",
        Description = "Select an item, then move it up or down.",
        Items = (function()
            local items = {}
            for i, name in ipairs(ItemOrder[cat]) do
                items[#items + 1] = { Id = name, Text = i .. ". " .. name }
            end
            return items
        end)(),
        PageSize = 6,
        Searchable = true,
    })

    catSection:ActionGroup({
        Id = "items-actions-" .. cat,
        Actions = {
            { Id = "up", Text = "Move up", Callback = function() moveItem(cat, -1) end },
            { Id = "down", Text = "Move down", Callback = function() moveItem(cat, 1) end },
            { Id = "reset", Text = "Reset", Callback = function()
                local names = {}
                for name in pairs(ITEM_CATEGORIES[cat]) do names[#names + 1] = name end
                table.sort(names, function(a, b) return ITEM_CATEGORIES[cat][a] > ITEM_CATEGORIES[cat][b] end)
                ItemOrder[cat] = names
                refreshItemList(cat)
            end },
        },
    })
end

local shopToggleSection = shopTab:Section({ Title = "Buying" })

shopToggleSection:Toggle({
    Id = "shop-enabled",
    Text = "Auto-buy items",
    Description = "Purchases the highest-scoring affordable item.",
    Default = true,
    Callback = function(v) Config.AutoShop = v end,
})

shopToggleSection:Toggle({
    Id = "auto-reroll",
    Text = "Reroll for wanted items",
    Description = "If no wanted item appears, reroll. Skips the shop when rerolls run out.",
    Default = true,
    Callback = function(v) Config.AutoReroll = v end,
})

shopToggleSection:Callout({
    Id = "reroll-note",
    Kind = "Info",
    Text = "Reroll behaviour",
    Content = "Free rerolls are used first, then paid ones while coins allow. "
        .. "If nothing wanted appears after all rerolls, the shop is skipped and coins are kept.",
})

-- Item category priority --------------------------------------------

local itemPrioritySection = shopTab:Section({
    Title = "Category priority",
    Description = "The first category is bought first. Select an entry, then move it.",
})

local function refreshCategoryOrder()
    local items = {}
    for i, cat in ipairs(Config.CategoryOrder) do
        items[#items + 1] = { Id = cat, Text = i .. ". " .. cat }
    end
    local list = window:Get("category-order")
    if list then list:SetItems(items, true) end
end

itemPrioritySection:ItemList({
    Id = "category-order",
    Text = "Buy order",
    Description = "Select a category, then use the arrows to move it.",
    Items = (function()
        local items = {}
        for i, cat in ipairs(Config.CategoryOrder) do
            items[#items + 1] = { Id = cat, Text = i .. ". " .. cat }
        end
        return items
    end)(),
    PageSize = 6,
    Searchable = false,
})

local function moveCategory(delta)
    local list = window:Get("category-order")
    if not list then return end
    local selected = list:Get()
    if not selected or selected == "" then
        window:Notify({ Title = "Select a category first", Kind = "Warning" })
        return
    end
    local order = Config.CategoryOrder
    local idx
    for i, name in ipairs(order) do if name == selected then idx = i break end end
    if not idx then return end
    local target = idx + delta
    if target < 1 or target > #order then return end
    order[idx], order[target] = order[target], order[idx]
    refreshCategoryOrder()
    list:Set(selected, true)
end

itemPrioritySection:ActionGroup({
    Id = "category-order-actions",
    Actions = {
        { Id = "up", Text = "Move up", Callback = function() moveCategory(-1) end },
        { Id = "down", Text = "Move down", Callback = function() moveCategory(1) end },
        { Id = "reset", Text = "Reset", Callback = function()
            Config.CategoryOrder = {
                "Bombs", "Beacons", "Eyes", "DamageBuffs", "Shots", "Orbits",
                "Rangs", "Chains", "Cooldowns", "Defense", "DamageOverTime", "Heals",
            }
            refreshCategoryOrder()
        end },
    },
})

-- Diagnostics -------------------------------------------------------

local diagSection = diagTab:Section({ Title = "Live status" })

local statusKV = diagSection:KeyValue({
    Id = "status",
    Items = {
        { Key = "Health", Value = "-" },
        { Key = "Enemies", Value = "-" },
        { Key = "Threats", Value = "-" },
        { Key = "Arena", Value = "-" },
        { Key = "Wave", Value = "-" },
        { Key = "Platform", Value = "-" },
        { Key = "Contact blocked", Value = "0" },
        { Key = "Hits fired", Value = "0" },
        { Key = "Coins", Value = "-" },
        { Key = "Server damage taken", Value = "-" },
    },
})

local function refreshStatus()
    local _, hum = getCharacter()
    local enemies = getEnemies()
    local threats = 0
    for _, e in ipairs(enemies) do
        if e.threat or e.boss then threats = threats + 1 end
    end
    local pg = LocalPlayer:FindFirstChild("PlayerGui")
    local hud = pg and pg:FindFirstChild("MainHUD")
    local frame = hud and hud:FindFirstChild("Frame")
    local arenaFrame = frame and frame:FindFirstChild("ArenaNumberFrame")
    local arena = arenaFrame and arenaFrame:FindFirstChild("ArenaTitle")
    local waveLabel = pg and pg:FindFirstChild("WaveNotification")
    waveLabel = waveLabel and waveLabel:FindFirstChild("Container")
    waveLabel = waveLabel and waveLabel:FindFirstChild("WaveLabel")

    local waveText = "-"
    if waveLabel and waveLabel.Text ~= "" then
        waveText = (waveLabel.Text:gsub("<.->", ""))
    end

    local serverDamage = "-"
    local okStats, stats = pcall(function()
        return ReplicatedStorage.RemoteEvents.Stats.RequestStats:InvokeServer({ isVictory = false })
    end)
    if okStats and type(stats) == "table" then
        for _, entry in ipairs(stats) do
            if type(entry) == "table" and entry.Name == "Damage Taken" then
                serverDamage = tostring(entry.Value)
            end
        end
    end

    local stats = LocalPlayer:FindFirstChild("leaderstats")
    local coins = stats and stats:FindFirstChild("Coins")

    statusKV:SetValue("Health", hum and (hum.Health .. "/" .. hum.MaxHealth) or "dead")
    statusKV:SetValue("Enemies", tostring(#enemies))
    statusKV:SetValue("Threats", tostring(threats))
    statusKV:SetValue("Arena", arena and arena.Text or "-")
    statusKV:SetValue("Wave", waveText)
    statusKV:SetValue("Platform", tostring(State.cornerIndex))
    statusKV:SetValue("Contact blocked", tostring(State.blockedContact))
    statusKV:SetValue("Hits fired", tostring(State.hits))
    statusKV:SetValue("Coins", coins and tostring(coins.Value) or "-")
    statusKV:SetValue("Server damage taken", serverDamage)
end

diagSection:Button({
    Id = "refresh",
    Text = "Refresh status",
    ActionText = "Refresh",
    Callback = refreshStatus,
})

window:Give(task.spawn(function()
    while true do
        task.wait(1)
        pcall(refreshStatus)
    end
end))

local configSection = diagTab:Section({ Title = "Configuration" })

configSection:Callout({
    Id = "config-note",
    Kind = "Info",
    Text = "Auto-save",
    Content = "Settings save automatically to config.json next to the scripts "
        .. "and load on the next run. Use the buttons below to save now or reset.",
})

configSection:ActionGroup({
    Id = "config-actions",
    Actions = {
        { Id = "save", Text = "Save now", Callback = function()
            if saveConfig() then
                window:Notify({ Title = "Saved", Content = CONFIG_PATH, Kind = "Success" })
            else
                window:Notify({ Title = "Save failed", Content = tostring(State.lastError), Kind = "Danger" })
            end
        end },
        { Id = "reset", Text = "Reset all", Callback = function()
            Config.FloatHeight = 100
            Config.CornerOffset = 55
            Config.CornerSwitch = 2.5
            Config.HazardSwitch = 0.35
            Config.FireRange = 400
            Config.PickupRange = 250
            Config.AutoShop = true
            Config.AutoReroll = true
            Config.AutoWave = true
            Config.AutoArena = true
            Config.BlockPhysical = true
            Config.CollectCoins = true
            Config.CollectPickups = true
            Config.UsePlatforms = true
            for k in pairs(SKIPPED_CATEGORIES) do SKIPPED_CATEGORIES[k] = nil end
            for k in pairs(SKIPPED_ITEMS) do SKIPPED_ITEMS[k] = nil end
            saveConfig()
            window:Notify({ Title = "Reset", Content = "Defaults saved. Reopen the window to refresh controls.", Kind = "Warning" })
        end },
    },
})

local errorSection = diagTab:Section({ Title = "Errors" })
errorSection:Label({ Id = "error-label", Text = "Last error", Description = "none" })

window:Give(task.spawn(function()
    while true do
        task.wait(1)
        local label = window:Get("error-label")
        if label and State.lastError then label:SetDescription(State.lastError) end
    end
end))

----------------------------------------------------------------------
-- startup
----------------------------------------------------------------------

installPhysicalBlocker()
unlockCamera()

-- Load saved settings before building platforms so the saved height applies.
local loaded = loadConfig()
buildPlatforms()

-- First run has nothing saved yet, so write the current defaults immediately.
if not loaded then saveConfig() end

-- Watch for setting changes and auto-save them.
window:Give(task.spawn(function()
    while true do
        task.wait(1)
        pcall(watchConfig)
    end
end))

window:Notify({
    Title = loaded and "Settings loaded" or "Ready",
    Content = loaded
        and "Restored your saved configuration."
        or "Platforms built, contact blocking on, camera unlocked.",
    Kind = "Success",
})

-- Publish the window so a reload or external script can reach the controls.
if getgenv then getgenv().__arenaWindow = window end

return window
