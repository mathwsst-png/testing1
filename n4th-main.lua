-- n4th-plant.lua | Auto Plant Cycle
-- N4TH_VERSION = "1.5.8"
-- Dibuat ulang dari nol (hanya bagian penting dari n4th-main.lua v6.7.42-fix71)
--   * Cari data game lewat getgc: World, Inventori, State (posisi), Hud (jangkauan), ItemDB, SetTile
--   * plantScan (port farmerScan): pindai SELURUH world, pilih baris yang sedang dikerjakan / terdekat
--   * Penanam paralel: tile yang masuk jangkauan langsung ditanam SAMBIL berjalan (tombol buatan WorldMenu.isDown)
--   * A* + followPath (port dari n4th-main.lua): pindah segmen / pindah baris otomatis, tidak berhenti
--     hanya karena segmen tempat berdiri sudah penuh; hanya di atas Dirt / Wooden Platform (bisa diatur)
--   * Seed habis -> respawn lewat handler tombol Respawn (tanpa klik menu), lalu lanjut tanam
--   * Fokus seed pilihan (tombol Seed): tanam & panen hanya seed itu. Semua pohon terpanen -> langsung respawn
--   * Blok hasil panen >= DropAt (200) -> jalan ke titik drop (tombol "Set titik drop"), drop, lalu lanjut kerja
--   * v1.4.0: panen selesai -> AMBIL drop hasil panen (blok/seed baru saja, bukan tumpukan lama) sampai blok 200 -> respawn
--             -> jalan ke titik drop -> berdiri di tengah tile + hadap arah yang sama seperti saat ditandai -> drop
--   * v1.5.0: setelah drop -> FASE BREAK: jalan ke posisi break, place + break di grid tile (seperti Auto Farm referensi),
--             blok habis -> isi ulang dari titik drop, ulangi sampai stok di titik drop habis -> lanjut tanam
-- Kontrol: tombol di layar, atau getgenv().N4TH_Plant.Start() / .Stop() / .Config

local G = (getgenv and getgenv()) or _G
local N4TH_VERSION = "1.5.8"
local UPDATE_URL = "https://raw.githubusercontent.com/mathwsst-png/nvm/main/nvmx-main.lua"
if G.N4TH_Plant and G.N4TH_Plant.Cleanup then pcall(G.N4TH_Plant.Cleanup) end

local P = {
    Version = N4TH_VERSION,
    UpdateStatus = "Siap",
    Running = false,
    Planted = 0,
    Respawns = 0,
    Harvested = 0,
    Phase = "PLANT",
    Got = {},              -- seed yang pernah dipanen (untuk cari blok hasil panen)
    Dropped = 0,
    Collected = 0,         -- jumlah drop hasil panen yang berhasil diambil
    Broken = 0, Placed = 0, -- statistik fase break
    Post = nil,            -- siklus pasca panen: "DROP" -> "BREAK" -> nil
    CollectDone = false,   -- sudah mengambil drop pada siklus panen ini
    DropOffUntil = 0,
    HarvestMark = 0,
    DropPoint = G.N4TH_PlantDrop, -- { x, y, world }: titik drop blok (tahan sampai script dijalankan ulang)
    BreakPoint = G.N4TH_PlantBreak, -- { x, y, world }: posisi break (tahan sampai script dijalankan ulang)
    Grid = G.N4TH_PlantGrid or {},  -- { ["dx,dy"] = true }: tile break relatif dari posisi break
    Status = "Menyiapkan...",
    Config = {
        SeedId = nil,          -- nil = pakai seed pertama yang ada di inventori
        PlantMs = 250,
        HarvestMs = 350,         -- jeda tiap tanam (minimal 140)
        RespawnRetrySec = 60,  -- seed masih kosong setelah respawn: ulangi respawn tiap sekian detik
        AutoStart = false,
        GroundFilter = true,   -- true = tanam HANYA di atas tanah pilihan di bawah; false = semua tanah padat
        PlantDirt = true,      -- Dirt (termasuk Grass)
        PlantWood = true,      -- Wooden Platform
        DropAt = 200,          -- blok hasil panen sebanyak ini -> pergi drop (maksimal inventori 200)
        CollectFirst = true,   -- panen selesai: ambil dulu drop hasil panen sebelum respawn
        CollectMaxSec = 180,   -- batas waktu mengambil drop per siklus
        BreakPhase = true,     -- setelah drop: place + break di grid, isi ulang dari titik drop
        PlaceMs = 250,         -- jeda setelah tiap place (fase break)
        BreakMs = 220,         -- jeda tiap pukulan (minimal 200)
        AfterBreakMs = 250,    -- jeda setelah block pecah
        BreakMaxSec = 3600,    -- batas waktu satu fase break
    },
}
G.N4TH_Plant = P
G.N4TH_PlantGrid = P.Grid
local function alive() return G.N4TH_Plant == P end

local floor, abs, min, max = math.floor, math.abs, math.min, math.max
local getgc_ = getgc or get_gc_objects

---------------------------------------------------------------------
-- SERVICES & TUNGGU GAME SIAP
---------------------------------------------------------------------
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LocalPlayer = Players.LocalPlayer
do
    local t0 = os.clock()
    while not LocalPlayer and os.clock() - t0 < 15 do task.wait(0.1) LocalPlayer = Players.LocalPlayer end
    assert(LocalPlayer, "[n4th-plant] LocalPlayer belum ada")
end
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui", 15)
assert(PlayerGui, "[n4th-plant] PlayerGui tidak ketemu")
if not game:IsLoaded() then game.Loaded:Wait() end
do
    local t0 = os.clock()
    while alive() and os.clock() - t0 < 30 do
        if LocalPlayer:GetAttribute("GameReady") == true and PlayerGui:FindFirstChild("GameGui") then break end
        task.wait(0.25)
    end
    task.wait(0.5)
end

---------------------------------------------------------------------
-- CARI DATA & FUNGSI GAME (getgc)
---------------------------------------------------------------------
local Refs = {}   -- World, Inv, State, Hud, SetTile, Net, Punch, Trees
local ItemDB = {}

local function consts(fn)
    for _, api in ipairs({ (debug and debug.getconstants) or false, getconstants or false }) do
        if type(api) == "function" then
            local ok, v = pcall(api, fn)
            if ok and type(v) == "table" and next(v) ~= nil then return v end
        end
    end
    return {}
end

local function upvalues(fn)
    for _, api in ipairs({ (debug and debug.getupvalues) or false, getupvalues or false }) do
        if type(api) == "function" then
            local ok, v = pcall(api, fn)
            if ok and type(v) == "table" and next(v) ~= nil then return v end
        end
    end
    return {}
end

local function isInventory(v)
    if type(rawget(v, "slots")) ~= "table" or type(rawget(v, "capacity")) ~= "number" then return false end
    if type(v.count) ~= "function" or type(v.remove) ~= "function" or type(v.add) ~= "function"
        or type(v.used) ~= "function" or type(v.select) ~= "function" or type(v.room) ~= "function" then return false end
    for _, slot in pairs(rawget(v, "slots")) do
        if type(slot) ~= "table" or type(slot.id) ~= "number" or type(slot.n) ~= "number" then return false end
    end
    return true
end

local function isWorld(v)
    return type(rawget(v, "fg")) == "table" and type(rawget(v, "bg")) == "table"
        and type(rawget(v, "w")) == "number" and type(rawget(v, "h")) == "number" and rawget(v, "spawn") ~= nil
end

local function isStateHolder(v)
    local fn = rawget(v, "state")
    if type(fn) ~= "function" then return false end
    local ok, s = pcall(fn)
    return ok and type(s) == "table" and type(s.x) == "number" and type(s.y) == "number"
        and s.facing ~= nil and s.vx ~= nil
end

-- ItemDB: key = id angka, value = { name=, hits=/solid=/kind="seed" ... }
local function itemDbSize(v)
    local checked, entries, named, meta, seeds, solids = 0, 0, 0, 0, 0, 0
    for id, item in pairs(v) do
        checked = checked + 1
        if type(id) == "number" and id >= 0 and id % 1 == 0 then
            entries = entries + 1
            if type(item) == "table" and type(rawget(item, "name")) == "string" and rawget(item, "name") ~= "" then
                named = named + 1
                if type(rawget(item, "hits")) == "number" or type(rawget(item, "solid")) == "boolean"
                    or rawget(item, "kind") == "seed" then meta = meta + 1 end
                if rawget(item, "kind") == "seed" then seeds = seeds + 1 end
                if rawget(item, "solid") == true then solids = solids + 1 end
            end
        end
        if checked >= 160 or entries >= 64 then break end
    end
    if entries >= 12 and named / entries >= 0.85 and meta >= 8 and (seeds > 0 or solids >= 4) then
        local n = 0
        for id in pairs(v) do if type(id) == "number" then n = n + 1 end end
        return n
    end
    return 0
end

local function isNet(v)
    for _, k in ipairs({ "call", "on", "worldTag" }) do if type(rawget(v, k)) ~= "function" then return false end end
    local punch = rawget(v, "punch")
    return type(rawget(v, "CALLS")) == "table" and type(rawget(v, "EVENTS")) == "table"
        and type(punch) == "table" and type(rawget(punch, "send")) == "function"
end

-- WorldMenu: modul input game (isDown dibaca untuk tombol kiri / kanan / lompat)
local function isMenu(v)
    return type(rawget(v, "mount")) == "function" and type(rawget(v, "isDown")) == "function"
        and type(rawget(v, "SKINS")) == "table" and type(rawget(v, "KEYS")) == "table"
        and type(rawget(v, "DEFAULT_SKIN")) == "number"
end

local isSetTileFn
function isSetTileFn(fn)
    local a, b, c = false, false, false
    for _, k in pairs(consts(fn)) do
        if k == "tile" or k == "SetTile" then a = true
        elseif k == "placedAt" then b = true
        elseif k == "flips" then c = true end
    end
    return a and b and c
end

-- Fungsi pukul game, mengikuti pengenal dari n4th-main.lua.
local function isPunchFn(fn)
    if type(fn) ~= "function" then return false end
    local c = consts(fn)
    local vend, mark, evt, miss, build, fg, bg = false, false, false, false, false, false, false
    for _, v in pairs(c) do
        if type(v) == "string" then
            local low = v:lower()
            if low:find("vending", 1, true) and (low:find("empty", 1, true) or low:find("first", 1, true)) then vend = true end
            if v == "newCrack" or v == "HarvestProvider" or low:find("crack", 1, true) then mark = true end
            if v == "punchEvent" then evt = true elseif v == "punch_miss" then miss = true
            elseif v == "mayBuild" then build = true elseif v == "fg" then fg = true elseif v == "bg" then bg = true end
        end
    end
    return (vend and mark) or (evt and miss and build and fg and bg)
end

local function scanGame()
    if type(getgc_) ~= "function" then return false, "executor tidak punya getgc()" end
    local ok, objects = pcall(getgc_, true)
    if not ok or type(objects) ~= "table" then ok, objects = pcall(getgc_) end
    if not ok or type(objects) ~= "table" then return false, "getgc gagal" end
    local bestDb, bestN, seen = nil, 0, 0
    for _, v in pairs(objects) do
        seen = seen + 1
        local tv = type(v)
        if tv == "table" then
            if not Refs.World and pcall(isWorld, v) and isWorld(v) then Refs.World = v end
            if not Refs.Inv then local o, y = pcall(isInventory, v) if o and y then Refs.Inv = v end end
            if not Refs.State then
                local o, y = pcall(isStateHolder, v)
                if o and y then Refs.State = rawget(v, "state") end
            end
            if not Refs.Hud then
                local o, y = pcall(function()
                    return type(rawget(v, "punchRange")) == "function" and type(rawget(v, "handPower")) == "function"
                end)
                if o and y then Refs.Hud = v end
            end
            if not Refs.Gems then
                local o, y = pcall(function() return type(rawget(v, "addGems")) == "function" end)
                if o and y then Refs.Gems = v end
            end
            if not Refs.Net then local o, y = pcall(isNet, v) if o and y then Refs.Net = v end end
            if not Refs.Menu then local o, y = pcall(isMenu, v) if o and y then Refs.Menu = v end end
            local o, n = pcall(itemDbSize, v)
            if o and n > bestN then bestDb, bestN = v, n end
        elseif tv == "function" and (not Refs.SetTile or not Refs.Punch) and v ~= isSetTileFn and v ~= isPunchFn then
            if not Refs.Punch and isPunchFn(v) then Refs.Punch = v end
            local own = false
            if isexecutorclosure then
                local o, r = pcall(isexecutorclosure, v)
                own = o and r or false
            end
            if not own and isSetTileFn(v) then Refs.SetTile = v end
        end
        if seen % 2000 == 0 then task.wait() end
    end
    if bestDb then ItemDB = bestDb end
    return Refs.World ~= nil and Refs.Inv ~= nil and Refs.State ~= nil and Refs.Menu ~= nil and bestDb ~= nil
end

-- Data pohon: [y * worldWidth + x] = { p = waktu tanam server }.
-- Struktur ini diambil dari fungsi World.tileChanged, sama seperti referensi utama.
local function findTreeRefs()
    Refs.Trees = nil
    local w = Refs.World
    if not w then return false end
    local function readUps(fn)
        return upvalues(fn)
    end
    for _, name in ipairs({ "tileChanged", "treeChanged", "setTree" }) do
        local root = rawget(w, name)
        if type(root) == "function" then
            local roots = readUps(root)
            local tables = {}
            for _, u in pairs(roots) do if type(u) == "table" and u ~= w then tables[u] = true end end
            for _, u in pairs(roots) do
                if type(u) == "function" then
                    for _, v in pairs(readUps(u)) do
                        if type(v) == "table" and tables[v] then Refs.Trees = v return true end
                    end
                end
            end
            for t in pairs(tables) do
                local n, good = 0, true
                for k, v in pairs(t) do
                    n = n + 1
                    if type(k) ~= "number" or (type(v) ~= "table" and type(v) ~= "number") then good = false break end
                    if n >= 4 then break end
                end
                if good then Refs.Trees = t return true end
            end
        end
    end
    -- Fallback: temukan tabel pohon dari GC berdasarkan timestamp server.
    local now = workspace:GetServerTimeNow()
    if type(getgc_) == "function" then
        local ok, objects = pcall(getgc_, true)
        if ok and type(objects) == "table" then
            for _, t in pairs(objects) do
                if type(t) == "table" and t ~= w and rawget(t, "fg") == nil then
                    local n, hits = 0, 0
                    for k, v in pairs(t) do
                        n = n + 1
                        if type(k) == "number" and type(v) == "table" and type(v.p) == "number" and abs(v.p-now) < 86400*90 then hits = hits + 1 end
                        if n > 40 then break end
                    end
                    if hits > 0 then Refs.Trees = t return true end
                end
            end
        end
    end
    return false
end

local function treeEntry(x, y)
    local w, t = Refs.World, Refs.Trees
    if not w or not t then return nil end
    local e = t[y * w.w + x]
    if type(e) == "number" then return { p = e } end
    return type(e) == "table" and e or nil
end

---------------------------------------------------------------------
-- DASAR: posisi, tile, inventori
---------------------------------------------------------------------
local function playerState()
    if not Refs.State then return nil end
    local ok, s = pcall(Refs.State)
    if ok and type(s) == "table" and type(s.x) == "number" and type(s.y) == "number" and s.active ~= false then
        return s
    end
end

local function fgIdAt(x, y)
    local w = Refs.World
    local row = w and w.fg[y]
    return (row and row[x]) or 0
end

local function invCount(id)
    if not Refs.Inv then return 0 end
    local ok, n = pcall(function() return Refs.Inv:count(id) end)
    return ok and n or 0
end

local function itemName(id)
    local it = ItemDB[id]
    return type(it) == "table" and it.name or ("Item #" .. tostring(id))
end

-- seed yang dipakai: pilihan manual, atau seed pertama di inventori
local function pickSeed()
    local want = P.Config.SeedId
    if want then return invCount(want) > 0 and want or nil end
    local best
    for _, slot in ipairs(Refs.Inv.slots) do
        if slot.id and (slot.n or 0) > 0 then
            local it = ItemDB[slot.id]
            if type(it) == "table" and it.kind == "seed" and (not best or slot.id < best) then best = slot.id end
        end
    end
    return best
end

-- daftar id seed yang ada di inventori (urut id), untuk tombol pilih seed
function P.seedList()
    local out = {}
    if Refs.Inv then
        for _, slot in ipairs(Refs.Inv.slots) do
            if slot.id and (slot.n or 0) > 0 then
                local it = ItemDB[slot.id]
                if type(it) == "table" and it.kind == "seed" and not table.find(out, slot.id) then out[#out + 1] = slot.id end
            end
        end
    end
    table.sort(out)
    return out
end

local function hudRange(name, def)
    local f = Refs.Hud and Refs.Hud[name]
    if type(f) == "function" then
        local ok, r = pcall(f)
        if ok and type(r) == "number" and r > 0 then return r end
    end
    return def
end

local function reach() return min(hudRange("punchRange", 2.5), hudRange("buildRange", 2.5)) - 0.08 end

local function stateReaches(s, tx, ty, R)
    return abs(tx + 0.5 - s.x) <= R and abs(ty + 0.5 - (s.y - 0.475)) <= R
end

local function solidAt(x, y)
    local w = Refs.World
    if x < 0 or x >= w.w or y >= w.h then return true end
    if y < 0 then return false end
    local id = fgIdAt(x, y)
    if id == 0 then return false end
    local it = ItemDB[id]
    if type(it) ~= "table" then return false end
    if it.combiner then
        local ok, shut = pcall(w.combinerShut, x, y)
        return (not ok) or (shut and true or false)
    end
    if it.vip then
        local ok, may = pcall(w.vipMay, x, y)
        return not (ok and may)
    end
    if it.entrance then
        local sw = w.switches and w.switches[y * w.w + x]
        if it.gate then return not (sw and sw.off == true) end
        if sw and sw.public then return false end
        local ok, may = pcall(function() return w.areas.mayBuild(w.lock, x, y) end)
        return not (ok and may)
    end
    return it.solid == true
end

-- tanah yang boleh dipakai (dikenali dari nama item): Dirt/Grass dan/atau Wooden Platform
local groundCache = {}
local function groundOk(id)
    local key = id .. (P.Config.PlantDirt and "d" or "-") .. (P.Config.PlantWood and "w" or "-")
    local c = groundCache[key]
    if c ~= nil then return c end
    local n = tostring(itemName(id)):lower()
    c = (P.Config.PlantDirt and (n:find("dirt", 1, true) ~= nil or n:find("grass", 1, true) ~= nil))
        or (P.Config.PlantWood and n:find("wooden platform", 1, true) ~= nil) or false
    groundCache[key] = c
    return c
end

-- boleh tanam seed di (x,y)? tile kosong, di bawahnya tanah padat / platform (bukan seed), dan area boleh dibangun
local function plantSpotOk(x, y, seedId)
    local w = Refs.World
    if x < 0 or y < 0 or x >= w.w or y + 1 >= w.h then return false end
    if fgIdAt(x, y) ~= 0 then return false end
    local below = fgIdAt(x, y + 1)
    if below == 0 then return false end
    local it = ItemDB[below]
    if type(it) ~= "table" or it.kind == "seed" then return false end
    if not (solidAt(x, y + 1) or it.platform) then return false end
    if P.Config.GroundFilter and not groundOk(below) then return false end
    local ok, res = pcall(function()
        if w.areas and type(w.areas.canEdit) == "function" and not w.areas.canEdit(x, y) then return false end
        if type(w.builderOk) == "function" and not w.builderOk(x, y, true) then return false end
        local seed = ItemDB[seedId]
        if seed and type(w.needsWay) == "function" and w.needsWay(seed)
            and type(w.wayBlocked) == "function" and w.wayBlocked(x, y) then
            return false
        end
        return true
    end)
    return (not ok) or res
end

-- place tile: fungsi game dulu, cadangan Net.tile / remote SetTile
local function sendSetTile(x, y, id)
    if Refs.SetTile then
        local ok = pcall(Refs.SetTile, "fg", x, y, id, false, false)
        if ok then return true end
    end
    if type(Refs.Net) == "table" and type(Refs.Net.tile) == "table" and type(Refs.Net.tile.send) == "function" then
        local ok = pcall(Refs.Net.tile.send, { layer = 1, x = x, y = y, id = id, flip = false })
        if not ok then return false end
    else
        local wr = ReplicatedStorage:FindFirstChild("WorldRemotes")
        local rem = wr and wr:FindFirstChild("SetTile")
        if not rem then return false end
        rem:FireServer("fg", x, y, id, false)
    end
    local row = Refs.World.fg[y]
    if row then row[x] = id end
    return true
end

local function plantSeed(x, y, id)
    if invCount(id) <= 0 then return false end
    if not sendSetTile(x, y, id) then return false end
    pcall(function() Refs.Inv:remove(id, 1) end)
    P.Planted = P.Planted + 1
    P.Status = ("Tanam %s (%d,%d)"):format(itemName(id), x, y)
    return true
end

---------------------------------------------------------------------
-- RESPAWN: jalankan handler tombol "Respawn" langsung (tanpa buka menu, tanpa klik mouse)
---------------------------------------------------------------------
local function fnHasConst(fn, name, depth)
    if type(fn) ~= "function" then return false end
    for _, c in pairs(consts(fn)) do if c == name then return true end end
    if depth < 2 then
        for _, v in pairs(upvalues(fn)) do
            if type(v) == "function" and fnHasConst(v, name, depth + 1) then return true end
        end
    end
    return false
end

local function connFunction(c)
    if type(c) == "function" then return c end
    local ok, fn = pcall(function() return c.Function end)
    if ok and type(fn) == "function" then return fn end
    if type(getconnectionfunction) == "function" then
        ok, fn = pcall(getconnectionfunction, c)
        if ok and type(fn) == "function" then return fn end
    end
end

local RespawnBtn, RespawnWhy
local function findRespawnButton()
    if RespawnBtn and RespawnBtn.Parent and RespawnBtn:IsDescendantOf(PlayerGui) then return RespawnBtn end
    RespawnBtn = nil
    if type(getconnections) ~= "function" then return nil, "getconnections tidak tersedia" end
    local root = PlayerGui:FindFirstChild("MenuGui")
    if not root then return nil, "MenuGui tidak ketemu" end
    local found = {}
    for _, o in ipairs(root:GetDescendants()) do
        if o:IsA("GuiButton") then
            local okS, sig = pcall(function() return o.Activated end)
            local okC, conns = false, nil
            if okS and sig then okC, conns = pcall(getconnections, sig) end
            if okC and type(conns) == "table" then
                for _, c in ipairs(conns) do
                    local fn = connFunction(c)
                    if fn and fnHasConst(fn, "respawn", 0) then found[#found + 1] = o break end
                end
            end
        end
    end
    if #found == 0 then return nil, "tombol Respawn tidak ketemu lewat isi handler" end
    if #found > 1 then return nil, #found .. " tombol cocok 'respawn' (ambigu), dibatalkan" end
    RespawnBtn = found[1]
    return RespawnBtn
end

local function respawnDirect()
    local btn, why = findRespawnButton()
    if not btn then RespawnWhy = why return false end
    for _, sigName in ipairs({ "Activated", "MouseButton1Click" }) do
        local okS, sig = pcall(function() return btn[sigName] end)
        if okS and sig then
            local okC, conns = pcall(getconnections, sig)
            if okC and type(conns) == "table" then
                local fired = false
                for _, c in ipairs(conns) do
                    if pcall(function() c:Fire() end) then fired = true end
                end
                if fired then return true end
            end
        end
    end
    RespawnWhy = "koneksi tombol Respawn tidak bisa dijalankan"
    return false
end

local function respawn()
    if respawnDirect() then return true end
    -- cadangan: matikan karakter Roblox biasa (kalau game memakainya)
    local ch = LocalPlayer.Character
    local hum = ch and ch:FindFirstChildOfClass("Humanoid")
    if hum then hum.Health = 0 return true end
    return false
end

-- respawn lalu tunggu sampai karakter benar-benar respawn, hidup, dan berdiri
local function respawnAndWait(live)
    local p0 = playerState()
    local x0, y0 = p0 and p0.x, p0 and p0.y
    if not respawn() then return false end
    local t0 = os.clock()
    while live() and os.clock() - t0 < 4 do
        local st = playerState()
        if st and (st.dead or (x0 and (abs(st.x - x0) > 4 or abs(st.y - y0) > 4))) then break end
        task.wait(0.1)
    end
    t0 = os.clock()
    while live() and os.clock() - t0 < 20 do
        local st = playerState()
        if st and not st.dead and st.grounded then break end
        task.wait(0.2)
    end
    task.wait(1)
    return true
end

---------------------------------------------------------------------
-- GERAK: tombol buatan lewat WorldMenu.isDown, lari menyusuri 1 baris
---------------------------------------------------------------------
local Input = { active = false, left = false, right = false, jump = false, down = false }
local OrigIsDown

local function isDownWrapper(saved, key, ...)
    if Input.active then
        if key == "keyLeft" then return Input.left end
        if key == "keyRight" then return Input.right end
        if key == "keyJump" then return Input.jump end
        if key == "keyDown" then return Input.down end
    end
    return OrigIsDown(saved, key, ...)
end

local function hookInput()
    if OrigIsDown then return true end
    local m = Refs.Menu
    if m and type(rawget(m, "isDown")) == "function" then
        OrigIsDown = rawget(m, "isDown")
        m.isDown = isDownWrapper
        return true
    end
    return false
end

local function unhookInput()
    local m = Refs.Menu
    if m and OrigIsDown and rawget(m, "isDown") == isDownWrapper then m.isDown = OrigIsDown end
    OrigIsDown = nil
end

local function releaseInput()
    Input.left, Input.right, Input.jump, Input.down = false, false, false, false
end

-- jalan ke targetX, lepas tombol saat cukup dekat untuk berhenti
local function steerX(s, targetX, tol)
    local dx = targetX - s.x
    local vx = s.vx or 0
    local decel = s.grounded and 48 or 17
    local dir = 0
    if abs(dx) > tol then
        dir = dx > 0 and 1 or -1
        if vx * dir > 0 and (vx * vx) / (2 * decel) >= abs(dx) - tol * 0.5 then dir = 0 end
    end
    Input.left = dir < 0
    Input.right = dir > 0
end

local function hazardAt(x, y)
    local it = ItemDB[fgIdAt(x, y)]
    return type(it) == "table" and (it.deadly or it.hurts or it.laser) and true or false
end

-- tile (x,y) bisa diinjak & dilewati: kosong (bukan block padat / bahaya) dan ada pijakan aman di bawahnya
local function standable(x, y)
    local w = Refs.World
    if x < 0 or x >= w.w or y < 0 or y + 1 >= w.h then return false end
    if solidAt(x, y) or hazardAt(x, y) or hazardAt(x, y + 1) then return false end
    local below = ItemDB[fgIdAt(x, y + 1)]
    return type(below) == "table" and (below.solid == true or below.platform == true)
end

-- Jalan sampai berdiri di tengah tile cx. true kalau sampai.
local function walkTo(cx, y, cond)
    local s0 = playerState()
    if not s0 then return false end
    local limit = 2 + abs(cx - s0.x) * 0.5
    local t0, lastX, lastT = os.clock(), s0.x, os.clock()
    while cond() do
        task.wait()
        local s = playerState()
        if not s or s.dead then return false end
        if s.grounded and floor(s.y - 0.475) ~= y then return false end -- jatuh / naik ke baris lain
        local dx = cx - s.x
        if abs(dx) > 1.2 then
            Input.left, Input.right = dx < 0, dx > 0   -- lari penuh
        else
            steerX(s, cx, 0.1)
        end
        if abs(dx) <= 0.3 and s.grounded and abs(s.vx or 0) < 2 then
            Input.left, Input.right = false, false
            return true
        end
        if os.clock() - lastT > 1.2 then                -- macet (tersangkut block)
            if abs(s.x - lastX) < 0.2 then return false end
            lastX, lastT = s.x, os.clock()
        end
        if os.clock() - t0 > limit then return false end
    end
    return false
end

local function live() return alive() and P.Running end

---------------------------------------------------------------------
-- PATHFINDING A* + GERAK ANTAR-TILE
-- Port dari n4th-main.lua: astar() + followPath() + execWalk/Fall/Jump/Gap/Stair
-- (tanpa block pijakan: hanya jalan, jatuh, lompat, lompati lubang, tangga lahan)
---------------------------------------------------------------------
local BadEdge = {}        -- [kunci langkah] = waktu habis (langkah yang gagal dihindari sementara)
local MoveCond = live     -- syarat gerak: false -> A* dan followPath berhenti
local Reach = nil         -- cache area yang bisa dijangkau dari posisi sekarang
local MAX_EXPAND = 8000

local function moveOk() return MoveCond() end

local function platformAt(x, y)
    local it = ItemDB[fgIdAt(x, y)]
    return type(it) == "table" and it.platform and true or false
end

local function openAt(x, y)
    return not solidAt(x, y) and not hazardAt(x, y)
end

-- ada pijakan aman di bawah tile ini?
local function realSupport(x, y)
    if hazardAt(x, y + 1) then return false end
    return solidAt(x, y + 1) or platformAt(x, y + 1)
end

-- tile tempat karakter berdiri (utamakan tile yang punya pijakan)
local function startNode(s)
    local ny = floor(s.y - 0.475)
    local nx = floor(s.x)
    if realSupport(nx, ny) then return nx, ny end
    local a, b = floor(s.x - 0.3), floor(s.x + 0.3 - 0.0001)
    for _, c in ipairs({ a, b }) do
        if c ~= nx and realSupport(c, ny) then return c, ny end
    end
    return nx, ny
end

local function heapPush(hf, hi, n, f, i)
    n = n + 1
    local k = n
    while k > 1 do
        local p = floor(k / 2)
        if hf[p] <= f then break end
        hf[k], hi[k] = hf[p], hi[p]
        k = p
    end
    hf[k], hi[k] = f, i
    return n
end

local function heapPop(hf, hi, n)
    local top = hi[1]
    local lf, li = hf[n], hi[n]
    hf[n], hi[n] = nil, nil
    n = n - 1
    if n > 0 then
        local k = 1
        while true do
            local c = k * 2
            if c > n then break end
            if c < n and hf[c + 1] < hf[c] then c = c + 1 end
            if lf <= hf[c] then break end
            hf[k], hi[k] = hf[c], hi[c]
            k = c
        end
        hf[k], hi[k] = lf, li
    end
    return top, n
end

local function reachOffsets(R)
    return floor(R), math.ceil(-R + 0.025), floor(R + 0.025)
end

-- Cari jalan termurah ke tile yang masuk "goals" (set indeks y*W+x).
-- Hasil: path | nil, exhausted (seluruh area sudah diperiksa, tidak ada jalan), closed
local function astar(sx, sy, goals, gx, gy, R)
    local w = Refs.World
    if not w then return nil, false, {} end
    local W, H = w.w, w.h
    local grid, worldName = w.fg, w.name
    local WH = W * H
    local dxm, dyLo, dyHi = reachOffsets(R)
    local oC, sC = {}, {}

    local function open(x, y)
        if x < 0 or x >= W or y >= H then return false end
        if y < 0 then return true end
        local i = y * W + x
        local v = oC[i]
        if v == nil then
            v = openAt(x, y)
            oC[i] = v
        end
        return v
    end

    local function sup(x, y)
        if x < 0 or x >= W or y < 0 or y >= H then return false end
        local i = y * W + x
        local v = sC[i]
        if v == nil then
            v = realSupport(x, y)
            sC[i] = v
        end
        return v
    end

    local function h(x, y)
        local dx = abs(gx - x) - R
        local dyRaw = gy - y
        local dy = abs(dyRaw) - R
        local vw = (dyRaw < 0) and 1.5 or 0.5
        return (dx > 0 and dx or 0) + vw * (dy > 0 and dy or 0)
    end

    local function isGoal(nx, ny)
        for ty = ny + dyLo, ny + dyHi do
            if ty >= 0 and ty < H then
                local base = ty * W
                for tx = nx - dxm, nx + dxm do
                    if tx >= 0 and tx < W and goals[base + tx] and not (tx == nx and ty == ny + 1) then
                        return true
                    end
                end
            end
        end
        return false
    end

    local ex, ey, ek, ec = {}, {}, {}, {}
    local n = 0
    local function add(x, y, kind, cost)
        n = n + 1
        ex[n], ey[n], ek[n], ec[n] = x, y, kind, cost
    end

    local function expand(x, y)
        n = 0
        for s = -1, 1, 2 do
            local ax = x + s
            if open(ax, y) then
                if sup(ax, y) then
                    add(ax, y, "walk", 1)
                else
                    -- jatuh sampai ketemu pijakan
                    local fy = y + 1
                    while fy < H and fy - y <= 40 and open(ax, fy) and not sup(ax, fy) do
                        fy = fy + 1
                    end
                    if fy < H and open(ax, fy) and sup(ax, fy) then
                        add(ax, fy, "fall", 1 + 0.5 * (fy - y))
                    end
                    -- lompati lubang 1-2 tile
                    if open(x, y - 1) and open(x, y - 2) then
                        for dist = 2, 3 do
                            local mx = x + (dist - 1) * s
                            if not (open(mx, y) and open(mx, y - 1) and open(mx, y - 2)) then break end
                            if dist == 3 and sup(mx, y) then break end
                            local bx = x + dist * s
                            if open(bx, y - 1) and open(bx, y - 2) then
                                for k = 0, 2 do
                                    if not open(bx, y + k) then break end
                                    if sup(bx, y + k) then
                                        add(bx, y + k, "gap", dist + 0.5 + 0.5 * k)
                                        break
                                    end
                                end
                            end
                        end
                    end
                end
            end
            -- lompat naik 1-3 tile (atas kepala harus kosong)
            for dy = 1, 3 do
                if not open(x, y - dy) then break end
                if open(x, y - dy - 1) and open(ax, y - dy) and sup(ax, y - dy) and open(ax, y - dy - 1) then
                    add(ax, y - dy, "jump", 1 + 1.5 * dy)
                end
            end
            -- tangga lahan: naik 1-2 tile ke lorong setinggi 1 tile
            for dy = 1, 2 do
                if open(x, y - 1) and (dy == 1 or open(x, y - 2)) and open(ax, y - dy) and sup(ax, y - dy)
                    and not (open(x, y - dy - 1) and open(ax, y - dy - 1)) then
                    add(ax, y - dy, "stair", 3 + 1.5 * dy)
                end
            end
        end
        return n
    end

    local startI = sy * W + sx
    local g, came, kind, closed = { [startI] = 0 }, {}, {}, {}
    local hf, hi, hn = {}, {}, 0
    hn = heapPush(hf, hi, hn, h(sx, sy), startI)
    local expanded, popped = 0, 0
    local now = os.clock()
    local nextSlice = now + 0.001

    while hn > 0 do
        popped = popped + 1
        if popped % 8 == 0 and os.clock() >= nextSlice then
            task.wait()
            if not moveOk() or Refs.World ~= w or w.fg ~= grid or w.name ~= worldName then
                return nil, false, closed
            end
            nextSlice = os.clock() + 0.001
        end
        local cur
        cur, hn = heapPop(hf, hi, hn)
        if not closed[cur] then
            closed[cur] = true
            local cx, cy = cur % W, floor(cur / W)
            if isGoal(cx, cy) then
                local path = {}
                local i = cur
                while i ~= startI do
                    local p = came[i]
                    path[#path + 1] = {
                        fx = p % W, fy = floor(p / W), x = i % W, y = floor(i / W),
                        kind = kind[i], key = p * WH + i,
                    }
                    i = p
                end
                for left = 1, floor(#path / 2) do
                    local right = #path - left + 1
                    path[left], path[right] = path[right], path[left]
                end
                return path, false, closed
            end
            expanded = expanded + 1
            if expanded > MAX_EXPAND then return nil, false, closed end
            local gc = g[cur]
            local cnt = expand(cx, cy)
            for k = 1, cnt do
                local ni = ey[k] * W + ex[k]
                if not closed[ni] then
                    local bad = BadEdge[cur * WH + ni]
                    if not (bad and bad > now) then
                        local ng = gc + ec[k]
                        local old = g[ni]
                        if old == nil or ng < old then
                            g[ni], came[ni], kind[ni] = ng, cur, ek[k]
                            hn = heapPush(hf, hi, hn, ng + h(ex[k], ey[k]), ni)
                        end
                    end
                end
            end
        end
    end
    return nil, true, closed -- tidak ada jalan sama sekali
end

-- tile (x,y) berdekatan dengan area yang bisa dijangkau?
local function reachNear(set, x, y, W)
    for dy = -1, 1 do
        local ty = y + dy
        if ty >= 0 then
            for dx = -1, 1 do
                local tx = x + dx
                if tx >= 0 and tx < W and set[ty * W + tx] then return true end
            end
        end
    end
    return false
end

-- daftar area terjangkau (hanya kalau startI ada di dalamnya, umur < 30 dtk)
local function reachFilter(startI)
    local c = Reach
    if c and c.world == Refs.World and os.clock() - c.at < 30 and c.set[startI] then return c.set end
    return nil
end

-- ---------- gerak ----------
local function frame()
    task.wait()
    return moveOk()
end

-- jalan sampai berdiri di tengah tile tujuan
local function execWalk(tx, ty, tolerance)
    tolerance = tolerance or 0.2
    local cx = tx + 0.5
    local s0 = playerState()
    if not s0 then return false end
    local limit = 1.5 + abs(cx - s0.x) * 0.35
    local t0 = os.clock()
    while frame() do
        local s = playerState()
        if not s or s.dead then return false end
        local nx, ny = floor(s.x), floor(s.y - 0.475)
        if s.grounded and ny ~= ty then return false end
        steerX(s, cx, min(0.1, tolerance * 0.5))
        if nx == tx and abs(s.x - cx) <= tolerance and s.grounded and abs(s.vx or 0) < 2 then
            Input.left, Input.right = false, false
            return true
        end
        if os.clock() - t0 > limit then return false end
    end
    return false
end

-- jalan ke pinggir lalu jatuh ke tile tujuan
local function execFall(e)
    local cx = e.x + 0.5
    local limit = 1.5 + 0.3 * (e.y - e.fy)
    local t0 = os.clock()
    while frame() do
        local s = playerState()
        if not s or s.dead then return false end
        steerX(s, cx, 0.1)
        if s.grounded then
            local nx, ny = floor(s.x), floor(s.y - 0.475)
            if ny == e.y then
                if nx == e.x and abs(s.x - cx) <= 0.25 then return true end
            elseif ny ~= e.fy then
                return false
            end
        end
        if os.clock() - t0 > limit then return false end
    end
    return false
end

-- lompat naik ke tile sebelah
local function execJump(e)
    if not execWalk(e.fx, e.fy) then return false end
    local dy = e.fy - e.y
    local top = e.y + 1
    local releaseY = top - ((dy == 1) and 0 or 0.4)
    local cx = e.x + 0.5
    releaseInput()
    if not frame() then return false end
    Input.jump = true
    local t0 = os.clock()
    local airborne = false
    while frame() do
        local s = playerState()
        if not s or s.dead then return false end
        if not s.grounded then airborne = true end
        if Input.jump and (s.y <= releaseY or (airborne and (s.vy or 0) >= 0)) then
            Input.jump = false
        end
        if s.y <= top + 0.25 then
            steerX(s, cx, 0.1)
        else
            steerX(s, e.fx + 0.5, 0.15)
        end
        if airborne and s.grounded then
            local nx, ny = floor(s.x), floor(s.y - 0.475)
            if ny == e.y then
                if nx == e.x and abs(s.x - cx) <= 0.25 then
                    Input.jump = false
                    return true
                end
            else
                return false
            end
        end
        if not airborne and os.clock() - t0 > 0.35 then return false end
        if os.clock() - t0 > 1.8 then return false end
    end
    return false
end

-- lompati lubang: ancang-ancang, lompat di ujung, rem di udara
local function execGap(e)
    if not execWalk(e.fx, e.fy) then return false end
    local s0 = playerState()
    if not s0 then return false end
    local dir = (e.x > e.fx) and 1 or -1
    local takeoff = e.fx + 0.5 + dir * 0.6
    local startY = s0.y
    local cx = e.x + 0.5
    releaseInput()
    local t0 = os.clock()
    local jumped, airborne, jumpAt = false, false, 0
    while frame() do
        local s = playerState()
        if not s or s.dead then return false end
        if not jumped then
            Input.left, Input.right = dir < 0, dir > 0
            if (s.x - takeoff) * dir >= 0 or not s.grounded then
                jumped, jumpAt = true, os.clock()
                Input.jump = s.grounded
            end
        else
            if not s.grounded then airborne = true end
            if Input.jump and (s.y <= startY - 1 or (airborne and (s.vy or 0) >= 0)) then
                Input.jump = false
            end
            steerX(s, cx, 0.1)
            if airborne and s.grounded then
                local nx, ny = floor(s.x), floor(s.y - 0.475)
                if ny == e.y then
                    if nx == e.x and abs(s.x - cx) <= 0.25 then return true end
                else
                    return false
                end
            end
            if not airborne and os.clock() - jumpAt > 0.35 then return false end
        end
        if os.clock() - t0 > 2.2 then return false end
    end
    return false
end

-- tangga lahan: naik 1-2 tile ke lorong setinggi 1 tile (3 cara dicoba)
local function execStair(e)
    if not execWalk(e.fx, e.fy) then return false end
    local dir = (e.x > e.fx) and 1 or -1
    local top = e.y + 1
    local hug = e.fx + 0.5 + dir * 0.17
    for try = 1, 3 do
        local t0 = os.clock()
        while frame() do
            local s = playerState()
            if not s or s.dead then return false end
            steerX(s, hug, 0.03)
            if abs(s.x - hug) <= 0.06 and abs(s.vx or 0) < 1 then break end
            if os.clock() - t0 > 0.8 then break end
        end
        releaseInput()
        if not frame() then return false end
        local s0 = playerState()
        if not s0 then return false end
        local y0 = s0.y
        Input.jump = true
        t0 = os.clock()
        local airborne, landed = false, nil
        while frame() do
            local s = playerState()
            if not s or s.dead then return false end
            if not s.grounded then airborne = true end
            if Input.jump and (s.y <= top - 0.1 or (airborne and (s.vy or 0) >= 0)) then
                Input.jump = false
            end
            local press = (try == 1 and s.y <= top + 0.02) or (try == 2 and s.y <= y0 - 0.15) or (try == 3 and s.y <= top + 0.25)
            if airborne and press then
                Input.right, Input.left = dir > 0, dir < 0
            else
                steerX(s, hug, 0.03)
            end
            if airborne and s.grounded then
                landed = floor(s.y - 0.475)
                break
            end
            if not airborne and os.clock() - t0 > 0.35 then break end
            if os.clock() - t0 > 1.8 then break end
        end
        releaseInput()
        if landed == e.y then
            return execWalk(e.x, e.y)
        end
        if landed ~= nil and landed ~= e.fy then return false end
        if not execWalk(e.fx, e.fy) then return false end
    end
    return false
end

-- jalankan seluruh path hasil A*; false kalau ada langkah yang gagal
local function followPath(path)
    local i = 1
    while i <= #path do
        if not moveOk() then return false end
        local e = path[i]
        local last, ok = i, false
        if e.kind == "walk" then
            -- langkah searah digabung jadi satu gerakan
            local dir = e.x - e.fx
            while path[last + 1] and path[last + 1].kind == "walk" and (path[last + 1].x - path[last + 1].fx) == dir do
                last = last + 1
            end
            P.Status = ("Jalan ke (%d,%d)"):format(path[last].x, path[last].y)
            ok = execWalk(path[last].x, path[last].y)
        elseif e.kind == "fall" then
            P.Status = ("Turun ke (%d,%d)"):format(e.x, e.y)
            ok = execFall(e)
        elseif e.kind == "jump" then
            P.Status = ("Lompat ke (%d,%d)"):format(e.x, e.y)
            ok = execJump(e)
        elseif e.kind == "gap" then
            P.Status = ("Lompati lubang ke (%d,%d)"):format(e.x, e.y)
            ok = execGap(e)
        elseif e.kind == "stair" then
            P.Status = ("Naik tangga ke (%d,%d)"):format(e.x, e.y)
            ok = execStair(e)
        end
        releaseInput()
        if not ok then
            BadEdge[e.key] = os.clock() + ((e.kind == "stair") and 5 or 20)
            return false
        end
        i = last + 1
    end
    return true
end

-- Pindah ke tile (tx,ty) lewat A*. true = sampai (atau sudah cukup dekat).
local function travelTo(tx, ty)
    local cur = playerState()
    if not cur or cur.dead then return false end
    local w = Refs.World
    local W = w.w
    local cx, cy = startNode(cur)
    local goal = { [ty * W + tx] = true }
    local path, exhausted, closed = astar(cx, cy, goal, tx, ty, 0.5)
    if not path and moveOk() then
        path, exhausted, closed = astar(cx, cy, goal, tx, ty, 1.2)
    end
    if not path then
        -- seluruh area sudah diperiksa dan tidak ada jalan: ingat area ini supaya
        -- tile di seberang jurang / di pulau lain tidak dicari berulang-ulang
        if exhausted then Reach = { set = closed, at = os.clock(), world = w } end
        return false
    end
    if #path == 0 then return execWalk(cx, cy, 0.3) end
    return followPath(path)
end

---------------------------------------------------------------------
-- AUTO PLANT
---------------------------------------------------------------------
local lastRespawn, emptyDone = 0, false
local Skip = {}    -- [y*W+x] = waktu habis (tile yang dilewati sementara)
local Tries = {}   -- [y*W+x] = berapa kali lewat tanpa berhasil ditanam
local Row = { y = nil }   -- baris yang sedang dikerjakan (dikunci sampai selesai)

-- Port farmerScan(): pindai SELURUH world mencari tile kosong yang punya pijakan.
-- Pilih baris yang sedang dikerjakan dulu, kalau tidak ada: baris terdekat dengan karakter.
-- Hasil: y baris, daftar tile (urut kiri -> kanan), jumlah baris kandidat. nil = tidak ada.
local function plantScan(px, py, startI, seedId)
    local w = Refs.World
    local W, H = w.w, w.h
    local now = os.clock()
    local filter = reachFilter(startI)
    local rows, scanned = {}, 0
    for y = 0, H - 2 do
        local frow, below = w.fg[y], w.fg[y + 1]
        if below then
            for x = 0, W - 1 do
                local id = frow and frow[x] or 0
                if id == 0 then
                    local b = below[x] or 0
                    if b ~= 0 then
                        local idx = y * W + x
                        local sk = Skip[idx]
                        if (not sk or sk < now)
                            and (not P.Config.GroundFilter or groundOk(b))
                            and (not filter or reachNear(filter, x, y, W)) then
                            local r = rows[y]
                            if not r then r = {} rows[y] = r end
                            r[#r + 1] = { x = x, y = y, idx = idx }
                        end
                    end
                end
            end
        end
        scanned = scanned + W
        if scanned >= 6000 then
            scanned = 0
            task.wait()
            if not live() then return nil end
        end
    end
    local order = {}
    for y in pairs(rows) do order[#order + 1] = y end
    local lock = Row.y
    local function rowKey(y) return (y == lock) and -1 or abs(y - py) end
    table.sort(order, function(a, b)
        local ka, kb = rowKey(a), rowKey(b)
        if ka ~= kb then return ka < kb end
        return a < b
    end)
    for _, y in ipairs(order) do
        local list = rows[y]
        table.sort(list, function(a, b) return a.x < b.x end)
        local ok = {}
        for _, t in ipairs(list) do
            if plantSpotOk(t.x, t.y, seedId) then
                ok[#ok + 1] = t
            else
                Skip[t.idx] = now + 120
            end
        end
        if #ok > 0 then
            Row.y = y
            return y, ok, #order
        end
    end
    Row.y = nil
    return nil
end

-- Satu putaran tanam: scan world -> pilih baris -> tanam sambil jalan (A* antar segmen / antar baris).
local function plantStep(s, id)
    local w = Refs.World
    local W = w.w
    local px, py = floor(s.x), floor(s.y - 0.475)
    local sx0, sy0 = startNode(s)
    P.Status = "Mencari tempat tanam di seluruh world..."
    local rowY, list, rowsLeft = plantScan(px, py, sy0 * W + sx0, id)
    if not live() then return end
    if not rowY then
        P.Status = "Tidak ada tempat tanam yang terjangkau di world"
        task.wait(1)
        return
    end
    if not hookInput() then
        P.Status = "WorldMenu.isDown tidak ketemu: tidak bisa berjalan"
        task.wait(1)
        return
    end

    -- urutan kunjungan: dari ujung terdekat menuju ujung satunya
    local order = list
    if #list > 1 and abs(px - list[#list].x) < abs(px - list[1].x) then
        order = {}
        for i = #list, 1, -1 do order[#order + 1] = list[i] end
    end

    -- penanam berjalan paralel dengan gerakan: tiap tile yang masuk jangkauan langsung ditanam
    local R = reach()
    local per = max(P.Config.PlantMs, 140) / 1000
    local active, done = true, {}
    task.spawn(function()
        while active and live() do
            local cur = playerState()
            if cur and not cur.dead then
                local sid = pickSeed()
                local bt, bd
                if sid then
                    for _, t in ipairs(list) do
                        if not done[t.idx] and stateReaches(cur, t.x, t.y, R) and fgIdAt(t.x, t.y) == 0 then
                            local d = abs(t.x + 0.5 - cur.x)
                            if not bd or d < bd then bt, bd = t, d end
                        end
                    end
                end
                if bt then
                    done[bt.idx] = true
                    plantSeed(bt.x, bt.y, sid)
                    task.wait(per)
                else
                    task.wait()
                end
            else
                task.wait(0.05)
            end
        end
    end)

    local function cond() return live() and pickSeed() ~= nil end
    local function pendingInReach(cur)
        local n = 0
        for _, t in ipairs(list) do
            if not done[t.idx] and fgIdAt(t.x, t.y) == 0 and stateReaches(cur, t.x, t.y, R) then n = n + 1 end
        end
        return n
    end

    P.Status = ("Tanam baris y %d: %d tempat (x %d..%d)"):format(rowY, #list, list[1].x, list[#list].x)
    MoveCond = cond
    Input.active = true
    local fails = 0
    for _, t in ipairs(order) do
        if not cond() then break end
        if not done[t.idx] and fgIdAt(t.x, t.y) == 0 then
            local cur = playerState()
            if not cur or cur.dead then break end
            if stateReaches(cur, t.x, t.y, R) then
                -- sudah terjangkau: biarkan penanam menyelesaikan, jangan lari meninggalkannya
                local lim = per * (pendingInReach(cur) + 1) + 0.3
                local t0 = os.clock()
                while cond() and not done[t.idx] and fgIdAt(t.x, t.y) == 0 and os.clock() - t0 < lim do
                    task.wait()
                end
            else
                -- di luar jangkauan (segmen lain / beda ketinggian): cari jalan A* ke sana
                P.Status = ("Pindah ke segmen berikutnya (%d,%d) baris y %d"):format(t.x, t.y, rowY)
                if not travelTo(t.x, t.y) then
                    Skip[t.idx] = os.clock() + 60
                    fails = fails + 1
                    if fails >= 3 then break end
                end
            end
        end
    end
    MoveCond = live
    releaseInput()
    Input.active = false
    task.wait(per + 0.1) -- tile terakhir sempat ditanam
    active = false

    -- hitung hasil: tile yang tetap kosong ditandai, setelah 4 kali gagal dilewati 60 detik
    local planted, hasSeed = 0, pickSeed() ~= nil
    for _, t in ipairs(list) do
        if fgIdAt(t.x, t.y) ~= 0 then
            Tries[t.idx] = nil
            planted = planted + 1
        elseif hasSeed then
            local n = (Tries[t.idx] or 0) + 1
            if n >= 4 then
                Skip[t.idx] = os.clock() + 60
                Tries[t.idx] = nil
            else
                Tries[t.idx] = n
            end
        end
    end
    if planted == 0 then task.wait(0.5) end
end

---------------------------------------------------------------------
-- BLOK HASIL PANEN PENUH -> DROP KE TITIK DROP
-- Blok hasil panen = id seed - 1 (sama dengan referensi). Inventori maksimal 200 per item,
-- jadi begitu blok >= DropAt, karakter jalan (A*) ke titik drop yang ditandai, drop, lalu lanjut kerja.
---------------------------------------------------------------------
local function blockOfSeed(seed)
    if not seed then return nil end
    local b = seed - 1
    local it = ItemDB[b]
    if type(it) == "table" and it.kind ~= "seed" and (it.seedId == nil or it.seedId == seed) then return b end
    return nil
end

local function dropPointOk()
    local d = P.DropPoint
    return d ~= nil and Refs.World ~= nil and d.world == Refs.World.name
end

-- blok yang sudah >= DropAt. Seed fokus dipilih -> hanya blok seed itu;
-- Auto (semua seed) -> blok dari seed yang pernah dipanen.
local function dropList(limitArg)
    local ids = {}
    local focus = P.Config.SeedId
    if focus then
        ids[focus] = true
    else
        for sid in pairs(P.Got) do ids[sid] = true end
    end
    local out, seen = {}, {}
    local limit = limitArg or P.Config.DropAt or 190
    for sid in pairs(ids) do
        local b = blockOfSeed(sid)
        if b and not seen[b] then
            seen[b] = true
            local n = invCount(b)
            if n >= limit then out[#out + 1] = { id = b, n = n } end
        end
    end
    return out
end

local dropCheckAt, dropCached = 0, false
local function dropDue()
    local now = os.clock()
    if now - dropCheckAt < 0.3 then return dropCached end
    dropCheckAt = now
    dropCached = dropPointOk() and now >= (P.DropOffUntil or 0) and #dropList() > 0
    return dropCached
end

-- drop pakai fungsi drop game (item jatuh di depan karakter)
local function dropItems(id, n, cond, noFlip)
    local f = Refs.Hud and rawget(Refs.Hud, "onDrop")
    if type(f) ~= "function" then return 0, "fungsi drop game tidak ketemu" end
    local left, flipped = n, false
    while left > 0 and cond() do
        local before = invCount(id)
        local amount = min(left, 200, before)
        if amount <= 0 then return n - left, nil end
        local ok, err = pcall(f, id, amount)
        if not ok then return n - left, tostring(err) end
        task.wait(0.7) -- game menolak drop yang terlalu cepat
        local got = before - invCount(id)
        if got > 0 then
            left = left - got
        elseif not flipped and not noFlip then
            -- di depan tembok / tidak boleh drop: hadap ke arah lain lalu coba lagi
            flipped = true
            local st = playerState()
            local right = st and (st.facing or 1) < 0
            Input.active = true
            Input.right, Input.left = right, not right
            task.wait(0.06)
            Input.right, Input.left = false, false
            task.wait(0.3)
        else
            return n - left, "tidak bisa drop di posisi ini"
        end
    end
    return n - left, nil
end

-- jalan sampai berdiri di tile (tx,ty): ulangi A* sampai sampai atau waktu habis
local function walkToTile(tx, ty, maxSec, cond)
    local w = Refs.World
    if not w or tx < 0 or ty < 0 or tx >= w.w or ty >= w.h then return false end
    local goal = { [ty * w.w + tx] = true }
    local t0, ok = os.clock(), false
    local alive_ = cond or live
    while alive_() and os.clock() - t0 < (maxSec or 60) do
        local s = playerState()
        if not s or s.dead then
            task.wait(0.3)
        else
            local sx, sy = startNode(s)
            if sx == tx and sy == ty and s.grounded then
                execWalk(tx, ty, 0.3)
                ok = true
                break
            end
            local path = astar(sx, sy, goal, tx, ty, 0.5)
            if not path then break end -- tidak ada jalan
            if #path > 0 then followPath(path) end
            releaseInput()
            task.wait(0.15)
        end
    end
    releaseInput()
    return ok
end

---------------------------------------------------------------------
-- POSISI & ARAH DROP: berdiri di tengah tile titik drop, hadap arah yang sama seperti saat ditandai
---------------------------------------------------------------------
local function facingNow()
    local st = playerState()
    return st and ((st.facing or 1) < 0 and -1 or 1) or 0
end

local function dropCentered(dx, dy)
    local st = playerState()
    return st ~= nil and st.grounded and floor(st.x) == dx and floor(st.y - 0.475) == dy
        and abs(st.x - (dx + 0.5)) <= 0.15
end

local function dropAligned(dx, dy, face)
    return dropCentered(dx, dy) and (face == nil or facingNow() == face)
end

-- face = -1 / 1 (nil = arah bebas). Masuk ke tile dari sisi belakang supaya karakter otomatis
-- menghadap arah tujuan, lalu berhenti di tengah tile.
local function alignDrop(dx, dy, face, cond)
    if dropAligned(dx, dy, face) then return true end
    if not hookInput() then return false end
    local prevCond = MoveCond
    MoveCond = cond
    Input.active = true
    if face and cond() and standable(dx - face, dy) and not solidAt(dx - face, dy - 1) then
        local st = playerState()
        if st and not (floor(st.x) == dx - face and floor(st.y - 0.475) == dy) then
            walkToTile(dx - face, dy, 10, cond)
        end
    end
    if cond() then execWalk(dx, dy, 0.12) end
    if face and cond() and facingNow() ~= face then
        -- cadangan: tekan arah tujuan sebentar
        Input.left, Input.right = face < 0, face > 0
        task.wait(0.05)
        Input.left, Input.right = false, false
        task.wait(0.2)
    end
    releaseInput()
    task.wait(0.15)
    MoveCond = prevCond
    return dropAligned(dx, dy, face)
end

-- Baca & verifikasi titik yang akan ditandai: karakter diam di tanah, tile punya pijakan, lalu posisi
-- (+ arah hadap kalau withFace) diselaraskan dengan fungsi yang SAMA dengan yang dipakai saat dipakai nanti.
-- Hasil: x, y, face   ATAU   nil, alasan
local function readMark(withFace)
    if P.Running then return nil, "Tekan STOP dulu, lalu tandai titiknya" end
    local w = Refs.World
    if not w then return nil, "Data game belum siap" end
    if not hookInput() then return nil, "WorldMenu.isDown tidak tersedia" end
    local st, stable, t0 = nil, 0, os.clock()
    while os.clock() - t0 < 3 do
        st = playerState()
        if not st or st.dead then return nil, "Posisi karakter belum terbaca" end
        if st.grounded and abs(st.vx or 0) < 0.05 and abs(st.vy or 0) < 0.05 then
            stable = stable + 1
            if stable >= 3 then break end
        else
            stable = 0
        end
        task.wait(0.1)
    end
    if stable < 3 then return nil, "Berdiri diam di tanah dulu (jangan lompat / jalan), lalu klik lagi" end
    local face = withFace and ((st.facing or 1) < 0 and -1 or 1) or nil
    local x, y = floor(st.x), floor(st.y - 0.475)
    if not realSupport(x, y) then return nil, ("Tile (%d,%d) tidak punya pijakan; berdiri di tengah block"):format(x, y) end
    if solidAt(x, y) or solidAt(x, y - 1) then return nil, "Tile berdiri tertutup block" end
    P.Status = "Menyelaraskan posisi..."
    local cond = function() return alive() end
    local ok = false
    for _ = 1, 3 do
        ok = alignDrop(x, y, face, cond)
        if ok or not alive() then break end
        task.wait(0.2)
    end
    releaseInput()
    Input.active = false
    if not ok then
        return nil, "Gagal menyelaraskan posisi / arah di tile ini (tengah tile atau hadap tidak tercapai). Coba tile lain"
    end
    return x, y, face
end

local function markDropPoint()
    local x, y, face = readMark(true)
    if not x then P.Status = tostring(y) return end
    P.DropPoint = { x = x, y = y, face = face, world = Refs.World.name }
    G.N4TH_PlantDrop = P.DropPoint
    P.Status = ("Titik drop disimpan (%d,%d) hadap %s%s"):format(x, y, face > 0 and "kanan" or "kiri",
        solidAt(x + face, y) and " | PERINGATAN: tile depan tertutup block" or "")
end

local function markBreakPoint()
    local x, y = readMark(false)
    if not x then P.Status = tostring(y) return end
    P.BreakPoint = { x = x, y = y, world = Refs.World.name }
    G.N4TH_PlantBreak = P.BreakPoint
    P.Status = ("Posisi break disimpan (%d,%d)"):format(x, y)
end

---------------------------------------------------------------------
-- AMBIL DROP HASIL PANEN (blok / seed yang BARU jatuh), sebelum respawn
-- Cara B: sebelum panen dimulai, semua drop yang sudah ada di world dicatat (Snap). Yang diambil
-- hanya drop yang TIDAK ada di catatan itu, jadi tumpukan lama tidak ikut diambil. Tambahan
-- pengaman: drop di sekitar titik drop (hasil drop sendiri) tidak pernah diambil.
---------------------------------------------------------------------
local Drops = { list = nil, update = nil }
local DropFail = {}   -- [uid] = waktu boleh dicoba lagi (drop yang ditolak server)
local CSkip, CTry = {}, {}   -- drop yang dilewati sementara / berapa kali dicoba
local Snap = nil      -- { world = nama, uids = { [uid] = true } }

local function isDropList(t)
    if type(t) ~= "table" or t == Refs.World then return false end
    local first = rawget(t, 1)
    if first == nil then return next(t) == nil end
    return type(first) == "table" and rawget(first, "uid") ~= nil and rawget(first, "frame") ~= nil
end

-- fungsi game yang mengurangi / menghapus drop (upvalue World.dropTaken yang memegang daftar drop yang sama)
local function findDropUpdate()
    local w, list = Refs.World, Drops.list
    local wd = w and rawget(w, "dropTaken")
    if type(wd) ~= "function" or not list then return false end
    for _, u in pairs(upvalues(wd)) do
        if type(u) == "function" then
            for _, uu in pairs(upvalues(u)) do
                if rawequal(uu, list) then Drops.update = u return true end
            end
        end
    end
    return false
end

local function findDropList()
    local w = Refs.World
    local dl = w and rawget(w, "dropList")
    if type(dl) == "function" then
        local ok, l = pcall(dl)
        if ok and isDropList(l) then
            if Drops.list ~= l then Drops.update = nil end
            Drops.list = l
            if not Drops.update then findDropUpdate() end
            return true
        end
    end
    if Drops.list then return true end
    local wd = w and rawget(w, "dropTaken")
    if type(wd) == "function" then
        for _, u in pairs(upvalues(wd)) do
            if not Drops.list and isDropList(u) then Drops.list = u
            elseif not Drops.update and type(u) == "function" then Drops.update = u end
        end
    end
    return Drops.list ~= nil
end

-- terapkan hasil ambil drop ke tampilan, sama seperti game (sisa > 0 -> dikurangi; 0 -> dihapus)
local function applyTaken(d, left)
    local list = Drops.list
    if not list or not table.find(list, d) then return end
    if not Drops.update then findDropUpdate() end
    if Drops.update then
        local ok = pcall(Drops.update, d, left)
        if ok then
            if left > 0 then
                d.flown = nil
                if typeof(d.frame) == "Instance" then pcall(function() d.frame.Visible = not d.culled end) end
            end
            return
        end
    end
    d.n = left
    if left > 0 then
        d.flown = nil
        if typeof(d.frame) == "Instance" then pcall(function() d.frame.Visible = not d.culled end) end
    else
        local i = table.find(list, d)
        if i then table.remove(list, i) end
        if typeof(d.frame) == "Instance" then pcall(function() d.frame:Destroy() end) end
    end
end

local function takeDrop(d)
    local w = Refs.World
    local worldTake = w and rawget(w, "takeDrop")
    if type(worldTake) ~= "function" then return false end
    if d.taking or d.pending or d.display or (d.n or 0) <= 0 then return false end
    local isGem = d.id == 112
    if d.armed == false and not isGem then return false end
    local now = os.clock()
    if DropFail[d.uid] and now < DropFail[d.uid] then return false end
    local amount = d.n
    if Refs.Inv and not isGem then
        local okr, room = pcall(function() return Refs.Inv:room(d.id) end)
        if okr and type(room) == "number" then amount = min(amount, room) end
    end
    if amount <= 0 then DropFail[d.uid] = now + 1 return false end
    d.taking = true
    if typeof(d.frame) == "Instance" then pcall(function() d.frame.Visible = false end) end
    local ok, taken = pcall(worldTake, d.uid, amount)
    d.taking = false
    if not (ok and type(taken) == "number" and taken > 0) then
        P.CollectFail = (P.CollectFail or 0) + 1
        P.CollectInfo = ("%s x%s di (%.1f,%.1f) balasan: %s"):format(tostring(itemName(d.id)), tostring(amount),
            tonumber(d.x) or 0, tonumber(d.y) or 0, ok and tostring(taken) or ("error " .. tostring(taken)))
        d.refused = os.clock()
        d.failN = (d.failN or 0) + 1
        DropFail[d.uid] = os.clock() + (P.GridCollect and min(1.5, 0.2 * d.failN) or min(8, d.failN))
        d.flown = nil
        if typeof(d.frame) == "Instance" then pcall(function() d.frame.Visible = not d.culled end) end
        return false
    end
    DropFail[d.uid] = nil
    if isGem then
        if Refs.Gems then pcall(function() Refs.Gems.addGems(taken) end) end
    elseif Refs.Inv then
        pcall(function() Refs.Inv:add(d.id, taken) end)
    end
    applyTaken(d, max(0, (d.n or 0) - taken))
    P.Collected = P.Collected + taken
    return true
end

-- catat semua drop yang sudah ada di world (dipanggil sebelum panen dimulai)
local function takeSnap()
    local w = Refs.World
    findDropList()
    local uids = {}
    for _, d in ipairs(Drops.list or {}) do
        if type(d) == "table" and d.uid ~= nil then uids[d.uid] = true end
    end
    Snap = { world = w and w.name, uids = uids, ok = Drops.list ~= nil }
end

-- id block hasil panen dari seed yang dipanen
local function harvestBlocks()
    local ids, seeds = {}, {}
    if P.Config.SeedId then seeds[P.Config.SeedId] = true
    else for sid in pairs(P.Got) do seeds[sid] = true end end
    for sid in pairs(seeds) do
        local b = blockOfSeed(sid)
        if b then ids[b] = true end
    end
    return ids
end

local function isHarvestDrop(d, blocks)
    if d.id == 112 then return false end -- gems tidak diambil
    if blocks[d.id] then return true end
    local it = ItemDB[d.id]
    return type(it) == "table" and it.kind == "seed"
end

-- drop di sekitar titik drop = hasil drop sendiri, tidak pernah diambil
local function inDropZone(d)
    local p = P.DropPoint
    if not p or not Refs.World or p.world ~= Refs.World.name then return false end
    local fx = p.x + 0.5 + (p.face or 0)
    return abs(d.x - fx) <= 3 and d.y >= p.y - 3 and d.y <= p.y + 10
end

-- drop yang memenuhi syarat dasar + filter(d). includeUnarmed = ikut hitung drop buangan sendiri
-- yang belum boleh dipungut (aturan game).
local function matchDrops(filter, now, includeUnarmed)
    local out, list = {}, Drops.list
    if not list then return out end
    for _, d in ipairs(list) do
        if type(d) == "table" and type(d.x) == "number" and type(d.y) == "number" and (d.n or 0) > 0
            and d.uid ~= nil and not d.taking and (includeUnarmed or d.armed ~= false or d.id == 112)
            and not (CSkip[d.uid] and now < CSkip[d.uid]) and filter(d) then
            out[#out + 1] = d
        end
    end
    return out
end

-- drop hasil panen BARU: tidak ada di catatan Snap, blok/seed, bukan di sekitar titik drop
local function freshFilter(blocks)
    return function(d)
        return Snap ~= nil and not Snap.uids[d.uid] and isHarvestDrop(d, blocks) and not inDropZone(d)
    end
end

-- tile tempat berdiri supaya badan menyentuh drop (drop yang masih jatuh: cari lantai di bawahnya)
local function dropStandTile(d)
    local w = Refs.World
    local fx, fy = floor(d.x), floor(d.y)
    if standable(fx, fy) then return fx, fy end
    if standable(fx, fy - 1) then return fx, fy - 1 end
    for k = 1, 8 do
        if fy + k < w.h - 1 and standable(fx, fy + k) then return fx, fy + k end
    end
    return nil
end

local function blockFull(blocks)
    for b in pairs(blocks) do
        if invCount(b) >= 200 then return true end
    end
    return false
end

-- Pengambil drop umum. opts: filter(d), full() -> berhenti kalau true, maxSec, label, emptyRounds,
-- waitPending (tunggu drop buangan sendiri jadi bisa dipungut). Hasil: true, alasan  /  false, pesan
local function collectLoop(opts)
    if not findDropList() then return false, "daftar drop game tidak ketemu" end
    if not hookInput() then return false, "WorldMenu.isDown tidak tersedia" end
    local t0, empty, pendingSince, nudged = os.clock(), 0, nil, false
    local maxSec = opts.maxSec or 60
    local label = opts.label or "Ambil drop"
    local result = "waktu habis"
    MoveCond = live
    Input.active = true
    while live() and os.clock() - t0 < maxSec do
        if opts.full and opts.full() then result = "penuh" break end
        local now = os.clock()
        local s = playerState()
        if not s or s.dead then
            task.wait(0.3)
        else
            findDropList()
            local fresh = matchDrops(opts.filter, now, false)
            if #fresh == 0 then
                if opts.waitPending and (not pendingSince or now - pendingSince < 6)
                    and #matchDrops(opts.filter, now, true) > 0 then
                    pendingSince = pendingSince or now
                    if not nudged and now - pendingSince > 1.5 then
                        -- drop buangan sendiri belum aktif: menjauh beberapa tile, lalu loop ini kembali memungutnya
                        nudged = true
                        local pend = matchDrops(opts.filter, now, true)[1]
                        if pend then
                            for _, off in ipairs({ -3, 3, -4, 4 }) do
                                local tx2, ty2 = dropStandTile({ x = floor(pend.x) + off + 0.5, y = pend.y })
                                if tx2 and walkToTile(tx2, ty2, 8) then break end
                            end
                        end
                        pendingSince = os.clock()
                    end
                    task.wait(0.3)
                else
                    empty = empty + 1
                    if empty >= (opts.emptyRounds or 3) then result = "habis" break end
                    task.wait(0.5)
                end
            else
                empty, pendingSince = 0, nil
                local cy = s.y - 0.475
                table.sort(fresh, function(a, b)
                    return abs(a.x - s.x) + abs(a.y - cy) < abs(b.x - s.x) + abs(b.y - cy)
                end)
                -- 1) yang sudah dekat: ambil langsung lewat fungsi game
                local took, target = false, nil
                for _, d in ipairs(fresh) do
                    local near = abs(d.x - s.x) <= 3.5 and abs(d.y - cy) <= 3.5
                    local backoff = DropFail[d.uid] and now < DropFail[d.uid]
                    if near and (d.failN or 0) < 2 and not backoff then
                        if takeDrop(d) then took = true end
                        task.wait(0.05)
                    elseif not target and not d.pending and not d.display then
                        target = d
                    end
                end
                -- 2) sisanya (jauh / ditolak server): jalan sampai badan menyentuhnya
                if not took and target then
                    local d = target
                    CTry[d.uid] = (CTry[d.uid] or 0) + 1
                    if CTry[d.uid] > 3 then
                        CSkip[d.uid] = os.clock() + 30
                    else
                        local tx, ty = dropStandTile(d)
                        if not tx then
                            CSkip[d.uid] = os.clock() + 15
                        else
                            P.Status = ("%s: %s (%d,%d), sisa %d"):format(label, itemName(d.id), tx, ty, #fresh)
                            local ok = walkToTile(tx, ty, 15)
                            if live() then
                                task.wait(0.25) -- game memungut sendiri saat badan menyentuh
                                if ok and (d.n or 0) > 0 and table.find(Drops.list or {}, d) then
                                    DropFail[d.uid] = nil
                                    takeDrop(d)
                                end
                            end
                            if not ok then CSkip[d.uid] = os.clock() + 10 end
                        end
                    end
                elseif not took then
                    task.wait(0.2)
                end
                if took then P.Status = ("%s: diambil %d"):format(label, P.Collected) end
                task.wait(0.05)
            end
        end
    end
    releaseInput()
    Input.active = false
    MoveCond = live
    return true, result
end

-- Ambil drop hasil panen sampai blok penuh (200) atau tidak ada lagi.
local function collectHarvest()
    if not Snap or not Snap.ok then P.Status = "Daftar drop lama belum tercatat; ambil drop dilewati (aman)" return false end
    local blocks = harvestBlocks()
    P.Status = "Panen selesai: menunggu drop jatuh..."
    task.wait(1.0)
    local ok, result = collectLoop({
        filter = freshFilter(blocks), full = function() return blockFull(blocks) end,
        maxSec = P.Config.CollectMaxSec or 180, label = "Ambil drop hasil panen",
    })
    if not ok then P.Status = tostring(result) .. "; ambil drop dilewati" return false end
    if result == "penuh" then P.Status = "Blok penuh (200): respawn..."
    elseif result == "habis" then P.Status = "Semua drop hasil panen sudah diambil" end
    return true
end

-- Pergi ke titik drop, jatuhkan blok yang penuh.
local function doDrop(limitArg)
    local items = dropList(limitArg)
    if #items == 0 then return end
    local s = playerState()
    if not s or s.dead then return end
    if not hookInput() then
        P.Status = "WorldMenu.isDown tidak ketemu: tidak bisa jalan ke titik drop"
        P.DropOffUntil = os.clock() + 60
        return
    end
    local d = P.DropPoint
    local face = d.face
    P.Status = ("Blok penuh: jalan ke titik drop (%d,%d)"):format(d.x, d.y)
    MoveCond = live
    Input.active = true
    -- jalan ke tile satu langkah di belakang titik drop, supaya masuk dari sisi yang benar
    local tx, ty = d.x, d.y
    if face and standable(d.x - face, d.y) and not solidAt(d.x - face, d.y - 1) then tx = d.x - face end
    local ok = walkToTile(tx, ty, 60)
    local why = (not ok) and "tidak bisa jalan ke titik drop" or nil
    if ok and live() then
        local aligned = false
        for _ = 1, 3 do
            aligned = alignDrop(d.x, d.y, face, live)
            if aligned or not live() then break end
            task.wait(0.2)
        end
        if live() and not aligned then ok, why = false, "posisi / arah hadap titik drop tidak pas (drop dibatalkan)" end
    end
    if ok and live() then
        task.wait(0.3)
        for _, it in ipairs(items) do
            if not live() then break end
            -- pastikan masih tepat di titik & arah yang sama sebelum tiap drop
            if not dropAligned(d.x, d.y, face) and not alignDrop(d.x, d.y, face, live) then
                ok, why = false, "bergeser dari titik drop (drop dibatalkan)"
                break
            end
            Input.active = true
            local got, err = dropItems(it.id, invCount(it.id), live, face ~= nil)
            P.Dropped = P.Dropped + got
            if got > 0 then P.Status = ("Drop %s x%d di titik drop"):format(itemName(it.id), got) end
            if err then ok, why = false, err break end
        end
    end
    releaseInput()
    Input.active = false
    MoveCond = live
    if not ok and live() then
        P.Status = "Drop gagal: " .. tostring(why)
        P.DropOffUntil = os.clock() + 60 -- jangan dicoba terus-menerus
    end
    dropCheckAt = 0
end

-- Boleh panen di sini? (cek izin area)
local function canWorkAt(x, y)
    local w = Refs.World
    local ok, res = pcall(function()
        if w.areas and type(w.areas.mayBuild) == "function" and not w.areas.mayBuild(w.lock, x, y) then
            return false
        end
        if type(w.builderOk) == "function" and not w.builderOk(x, y, false) then
            return false
        end
        return true
    end)
    return (not ok) or res
end

local HSkip = {}   -- [y*W+x] = waktu habis (pohon yang dilewati sementara)
local HTries = {}  -- [y*W+x] = berapa kali lewat tanpa berhasil dipanen
local HRow = { y = nil }

-- Pindai SELURUH world mencari pohon yang sudah siap panen
-- (waktu server >= waktu tanam + durasi grow dari ItemDB).
-- Pilih baris yang sedang dikerjakan dulu, kalau tidak ada: baris terdekat dengan karakter.
-- Hasil: y baris, daftar pohon (urut kiri -> kanan), detik sampai pohon berikutnya matang,
--        jumlah semua pohon seed fokus di world (siap + masih tumbuh).
local function harvestScan(px, py, startI)
    local w = Refs.World
    local W, H = w.w, w.h
    local now = os.clock()
    local st = workspace:GetServerTimeNow()
    local filter = reachFilter(startI)
    local focus = P.Config.SeedId -- nil = semua seed
    local rows, nextReady, scanned, total = {}, nil, 0, 0
    for y = 0, H - 1 do
        local frow = w.fg[y]
        if frow then
            for x = 0, W - 1 do
                local id = frow[x]
                if id and id ~= 0 then
                    local item = ItemDB[id]
                    if type(item) == "table" and item.kind == "seed" and (not focus or id == focus) then
                        total = total + 1
                        local entry = treeEntry(x, y)
                        if entry and type(entry.p) == "number" then
                            local readyAt = entry.p + (item.grow or 0)
                            if st >= readyAt then
                                local idx = y * W + x
                                local sk = HSkip[idx]
                                if (not sk or sk < now) and (not filter or reachNear(filter, x, y, W)) then
                                    local r = rows[y]
                                    if not r then r = {} rows[y] = r end
                                    r[#r + 1] = { x = x, y = y, idx = idx, id = id }
                                end
                            elseif not nextReady or readyAt - st < nextReady then
                                nextReady = readyAt - st
                            end
                        end
                    end
                end
            end
        end
        scanned = scanned + W
        if scanned >= 6000 then
            scanned = 0
            task.wait()
            if not live() then return nil, nil, nextReady, total end
        end
    end
    local order = {}
    for y in pairs(rows) do order[#order + 1] = y end
    local lock = HRow.y
    local function rowKey(y) return (y == lock) and -1 or abs(y - py) end
    table.sort(order, function(a, b)
        local ka, kb = rowKey(a), rowKey(b)
        if ka ~= kb then return ka < kb end
        return a < b
    end)
    for _, y in ipairs(order) do
        local list = rows[y]
        table.sort(list, function(a, b) return a.x < b.x end)
        local ok = {}
        for _, t in ipairs(list) do
            if canWorkAt(t.x, t.y) then
                ok[#ok + 1] = t
            else
                HSkip[t.idx] = now + 120
            end
        end
        if #ok > 0 then
            HRow.y = y
            return y, ok, nextReady, total
        end
    end
    HRow.y = nil
    return nil, nil, nextReady, total
end

-- Satu putaran panen: scan world -> pilih baris -> jalan (A*) ke pohon siap -> pukul yang terjangkau.
-- Hasil: "work" | "idle" (tidak ada pohon siap) | "wait"
local function harvestStep(s)
    if not Refs.Trees and not findTreeRefs() then
        P.Status = "Data pohon belum terbaca; harvest ditahan"
        task.wait(2)
        return "wait"
    end
    if not Refs.Punch then
        P.Status = "Fungsi pukul belum terbaca; harvest ditahan"
        task.wait(2)
        return "wait"
    end
    local w = Refs.World
    local W = w.w
    local px, py = floor(s.x), floor(s.y - 0.475)
    local sx0, sy0 = startNode(s)
    P.Status = "Mencari pohon siap panen di seluruh world..."
    local rowY, list, nextReady, total = harvestScan(px, py, sy0 * W + sx0)
    if not live() then return "wait" end
    if not rowY then
        if nextReady then
            P.Status = ("Menunggu pohon matang (%ds)"):format(max(0, math.ceil(nextReady)))
        else
            P.Status = "Tidak ada pohon siap panen / data pohon kosong"
        end
        task.wait(1)
        return "idle", total, nextReady
    end
    if not hookInput() then
        P.Status = "WorldMenu.isDown tidak tersedia"
        task.wait(1)
        return "wait"
    end

    -- urutan kunjungan: dari ujung terdekat menuju ujung satunya
    local order = list
    if #list > 1 and abs(px - list[#list].x) < abs(px - list[1].x) then
        order = {}
        for i = #list, 1, -1 do order[#order + 1] = list[i] end
    end

    -- pemanen berjalan paralel dengan gerakan: tiap pohon yang masuk jangkauan langsung dipukul
    local R = reach()
    local per = max(P.Config.HarvestMs or 350, 180) / 1000
    local active, done = true, {}
    task.spawn(function()
        while active and live() do
            local cur = playerState()
            if cur and not cur.dead then
                local target, dist
                for _, t in ipairs(list) do
                    if not done[t.idx] and fgIdAt(t.x, t.y) == t.id and stateReaches(cur, t.x, t.y, R) then
                        local d = abs(t.x + 0.5 - cur.x)
                        if not dist or d < dist then target, dist = t, d end
                    end
                end
                if target then
                    done[target.idx] = true
                    local before = fgIdAt(target.x, target.y)
                    local ok = pcall(Refs.Punch, target.x, target.y, nil, nil)
                    if ok then
                        local deadline = os.clock() + 1.2
                        repeat task.wait(0.05) until not live() or fgIdAt(target.x, target.y) ~= before or os.clock() >= deadline
                        if fgIdAt(target.x, target.y) ~= before then
                            P.Harvested = P.Harvested + 1
                            P.Got[target.id] = true
                            P.Status = ("Panen %s (%d,%d)"):format(itemName(target.id), target.x, target.y)
                        else
                            P.Status = ("Pohon belum berhasil dipanen (%d,%d)"):format(target.x, target.y)
                        end
                    end
                    task.wait(per)
                else
                    task.wait()
                end
            else
                task.wait(0.05)
            end
        end
    end)

    -- berhenti kalau blok hasil panen sudah penuh (step() yang membawa ke titik drop)
    local function cond() return live() and not dropDue() end
    local function pendingInReach(cur)
        local n = 0
        for _, t in ipairs(list) do
            if not done[t.idx] and fgIdAt(t.x, t.y) == t.id and stateReaches(cur, t.x, t.y, R) then n = n + 1 end
        end
        return n
    end

    P.Status = ("Panen baris y %d: %d pohon siap (x %d..%d)"):format(rowY, #list, list[1].x, list[#list].x)
    MoveCond = cond
    Input.active = true
    local fails = 0
    for _, t in ipairs(order) do
        if not cond() then break end
        if not done[t.idx] and fgIdAt(t.x, t.y) == t.id then
            local cur = playerState()
            if not cur or cur.dead then break end
            if stateReaches(cur, t.x, t.y, R) then
                -- sudah terjangkau: biarkan pemanen menyelesaikan, jangan lari meninggalkannya
                local lim = (per + 0.4) * (pendingInReach(cur) + 1) + 0.3
                local t0 = os.clock()
                while cond() and not done[t.idx] and fgIdAt(t.x, t.y) == t.id and os.clock() - t0 < lim do
                    task.wait()
                end
            else
                -- di luar jangkauan (segmen lain / baris lain): cari jalan A* ke pohon itu
                P.Status = ("Menuju pohon siap panen (%d,%d)"):format(t.x, t.y)
                if not travelTo(t.x, t.y) then
                    HSkip[t.idx] = os.clock() + 60
                    fails = fails + 1
                    if fails >= 3 then break end
                end
            end
        end
    end
    MoveCond = live
    releaseInput()
    Input.active = false
    task.wait(per + 0.3) -- pohon terakhir sempat dipukul
    active = false

    -- pohon yang tetap berdiri ditandai, setelah 4 kali gagal dilewati 60 detik
    local got = 0
    for _, t in ipairs(list) do
        if fgIdAt(t.x, t.y) ~= t.id then
            HTries[t.idx] = nil
            got = got + 1
        else
            local n = (HTries[t.idx] or 0) + 1
            if n >= 4 then
                HSkip[t.idx] = os.clock() + 60
                HTries[t.idx] = nil
            else
                HTries[t.idx] = n
            end
        end
    end
    if got == 0 then task.wait(0.5) end
    return "work"
end

---------------------------------------------------------------------
-- FASE BREAK (port Auto Farm referensi): setelah drop di titik drop, jalan ke posisi break, lalu
-- place + break di grid tile. Blok habis -> isi ulang dari titik drop. Selesai kalau stok di titik drop habis.
---------------------------------------------------------------------
local PlacedAt, BreakSkip = {}, {}

local function breakReady()
    local bp = P.BreakPoint
    if type(bp) ~= "table" or not Refs.World or bp.world ~= Refs.World.name then
        return false, "posisi break belum diatur (tekan Set posisi break)"
    end
    if next(P.Grid) == nil then return false, "grid tile belum dipilih" end
    if not Refs.Punch then return false, "fungsi pukul belum terbaca" end
    return true
end

-- tile grid mutlak = posisi break + offset (selalu dihitung dari posisi break, bukan posisi karakter)
local function gridTiles()
    local bp, out = P.BreakPoint, {}
    for key in pairs(P.Grid) do
        local dx, dy = string.match(key, "^(-?%d+),(-?%d+)$")
        if dx then out[#out + 1] = { x = bp.x + tonumber(dx), y = bp.y + tonumber(dy), dx = tonumber(dx), dy = tonumber(dy) } end
    end
    table.sort(out, function(a, b)
        if a.dy ~= b.dy then return a.dy < b.dy end
        return a.dx < b.dx
    end)
    return out
end

-- drop hasil break jatuh ke bawah tile: area ikut kolom di bawah tile (maks 8 tile)
local function inGridArea(d, tiles)
    for _, t in ipairs(tiles) do
        if d.x >= t.x - 0.9 and d.x < t.x + 1.9 and d.y >= t.y - 3.9 and d.y < t.y + 1.9 + 8 then return true end
    end
    return false
end

-- sama seperti referensi: SEMUA drop (block, seed, gems, apa pun) di area tile grid diambil,
-- kecuali yang ada di sekitar titik drop. blockId tidak dipakai lagi (dipertahankan demi kompatibilitas).
local function gridFilter(blockId, tiles)
    return function(d)
        if inDropZone(d) then return false end
        return inGridArea(d, tiles)
    end
end

-- ambil cepat drop yang sudah dekat (tanpa jalan)
local function quickTake(filter)
    local s = playerState()
    if not s or s.dead then return 0 end
    local cy, n = s.y - 0.475, 0
    for _, d in ipairs(matchDrops(filter, os.clock(), false)) do
        if abs(d.x - s.x) <= 3.5 and abs(d.y - cy) <= 3.5 and (d.failN or 0) < 3 then
            DropFail[d.uid] = nil
            if takeDrop(d) then n = n + 1 end
        end
    end
    return n
end

-- port forceTakeTiles referensi: paksa ambil (remote) semua drop di area tile grid sampai habis / waktu habis.
-- Abaikan backoff; kalau ditolak terus (>3 putaran) cadangan: jalan / sentuhan badan lewat collectLoop.
local function forceTakeTiles(tiles, maxSec, quick)
    local t0, rounds = os.clock(), 0
    while live() and os.clock() - t0 < maxSec do
        if not findDropList() then return end
        local pending = {}
        for _, d in ipairs(Drops.list or {}) do
            if type(d) == "table" and type(d.x) == "number" and type(d.y) == "number" and (d.n or 0) > 0
                and not d.taking and (d.armed ~= false or d.id == 112) and not inDropZone(d)
                and not (quick and (d.failN or 0) >= 3) and inGridArea(d, tiles) then
                pending[#pending + 1] = d
            end
        end
        if #pending == 0 then return end
        rounds = rounds + 1
        if rounds > 2 then
            collectLoop({
                filter = function(d) return not inDropZone(d) and inGridArea(d, tiles) end,
                maxSec = 6, emptyRounds = 1, label = "Ambil drop grid",
            })
            return
        end
        for _, d in ipairs(pending) do
            DropFail[d.uid] = nil
            task.spawn(takeDrop, d)
        end
        task.wait(0.12)
    end
end

-- port Drops.waitSpawn referensi: tile baru pecah -> drop datang dari server (sesuai ping).
-- Tunggu sampai ada drop di area grid (atau batas waktu), lalu ambil paksa; sapu lagi sebentar
-- untuk drop kedua (seed / gems datang terpisah dari block).
local function takeAfterBreak(tiles)
    local ping = 0.1
    pcall(function() ping = game:GetService("Players").LocalPlayer:GetNetworkPing() end)
    local limit = math.clamp(0.25 + 2.5 * ping, 0.4, 1.0)
    local t0 = os.clock()
    while live() and os.clock() - t0 < limit do
        local found = false
        if findDropList() then
            for _, d in ipairs(Drops.list or {}) do
                if type(d) == "table" and type(d.x) == "number" and type(d.y) == "number" and (d.n or 0) > 0
                    and not d.taking and not inDropZone(d) and inGridArea(d, tiles) then
                    found = true
                    break
                end
            end
        end
        if found then break end
        task.wait(0.03)
    end
    forceTakeTiles(tiles, 1.0)
    task.wait(0.2)
    forceTakeTiles(tiles, 0.6)
    -- port Drops.touchAll / visitDrop referensi: aturan game memungut lewat SENTUHAN badan (< 0.6 tile mendatar,
    -- setinggi badan). Kalau remote ditolak server, drop yang tersisa didatangi; yang di atas kepala dikenai lompat kecil.
    if not live() then return end
    local left = {}
    for _, d in ipairs(Drops.list or {}) do
        if type(d) == "table" and type(d.x) == "number" and type(d.y) == "number" and (d.n or 0) > 0
            and not inDropZone(d) and inGridArea(d, tiles) and (d.armed ~= false or d.id == 112) then
            left[#left + 1] = d
        end
    end
    if #left == 0 then return end
    P.Status = ("Remote ditolak (%d drop): ambil dengan sentuhan badan"):format(#left)
    collectLoop({
        filter = function(d) return not inDropZone(d) and inGridArea(d, tiles) end,
        maxSec = 8, emptyRounds = 1, label = "Sentuh drop grid",
    })
    -- drop di atas kepala: lompat sekali supaya kena badan
    local cur = playerState()
    if live() and cur and cur.grounded then
        for _, d in ipairs(Drops.list or {}) do
            if type(d) == "table" and type(d.x) == "number" and (d.n or 0) > 0 and not inDropZone(d)
                and abs(d.x - cur.x) <= 0.9 and d.y < cur.y - 0.9 and d.y > cur.y - 2.6 then
                Input.active = true
                Input.jump = true
                task.wait(0.25)
                Input.jump = false
                local t1 = os.clock()
                repeat
                    task.wait(0.05)
                    local c = playerState()
                until not c or c.grounded or os.clock() - t1 > 1.5
                releaseInput()
                Input.active = false
                break
            end
        end
    end
end

-- block yang dipakai fase break = blok hasil panen: yang masih ada di inventori, atau stok di titik drop
local function pickBreakBlock()
    local blocks, best = harvestBlocks(), nil
    for b in pairs(blocks) do
        if invCount(b) > 0 and (not best or b < best) then best = b end
    end
    if best then return best end
    if dropPointOk() and findDropList() then
        for _, d in ipairs(Drops.list or {}) do
            if type(d) == "table" and blocks[d.id] and (d.n or 0) > 0 and type(d.x) == "number"
                and type(d.y) == "number" and inDropZone(d) and (not best or d.id < best) then
                best = d.id
            end
        end
    end
    return best
end

-- balik persis ke posisi break (tile sama + tengah tile)
local function breakHome(cond)
    local bp = P.BreakPoint
    if not bp then return false end
    if dropCentered(bp.x, bp.y) then return true end
    if not hookInput() then return false end
    local s = playerState()
    if not s or s.dead then return false end
    local ok = true
    if not (floor(s.x) == bp.x and floor(s.y - 0.475) == bp.y and s.grounded) then
        local prev = MoveCond
        MoveCond = cond
        Input.active = true
        ok = walkToTile(bp.x, bp.y, 45, cond)
        MoveCond = prev
    end
    if ok then
        for _ = 1, 2 do
            if alignDrop(bp.x, bp.y, nil, cond) then break end
        end
    end
    releaseInput()
    Input.active = false
    return dropCentered(bp.x, bp.y)
end

-- isi ulang: ambil blok dari titik drop sampai inventori penuh / stok habis. Hasil: jumlah yang didapat
local function refillFromDrop(blockId)
    if not dropPointOk() then return 0 end
    local before = invCount(blockId)
    P.Status = "Blok habis: isi ulang dari titik drop..."
    collectLoop({
        filter = function(d) return d.id == blockId and inDropZone(d) end,
        full = function() return invCount(blockId) >= 200 end,
        maxSec = 90, waitPending = true, label = "Isi ulang blok dari titik drop",
    })
    return invCount(blockId) - before
end

-- satu putaran: ambil sisa drop, place semua tile kosong, lalu pukul semua tile sampai pecah. true kalau ada aksi
local function breakRound(blockId, tiles, gf)
    local acted = false
    local R = reach()
    local first = playerState()
    if not first or first.dead then return false end
    forceTakeTiles(tiles, 1.5)
    -- 1) place
    for _, t in ipairs(tiles) do
        if not live() then break end
        local cur = playerState()
        if not cur or cur.dead or invCount(blockId) <= 0 then break end
        local key = t.x .. "," .. t.y
        if fgIdAt(t.x, t.y) == 0 and stateReaches(cur, t.x, t.y, R) and canWorkAt(t.x, t.y)
            and not (BreakSkip[key] and os.clock() < BreakSkip[key]) then
            if sendSetTile(t.x, t.y, blockId) then
                pcall(function() Refs.Inv:remove(blockId, 1) end)
                PlacedAt[key] = os.clock()
                P.Placed = P.Placed + 1
                acted = true
                P.Status = ("Place %s (%d,%d)"):format(itemName(blockId), t.x, t.y)
                task.wait(max(P.Config.PlaceMs or 250, 140) / 1000)
            end
        end
    end
    -- 2) break (bergantian, 1 pukulan tiap jeda)
    local active = {}
    for _, t in ipairs(tiles) do
        local id = fgIdAt(t.x, t.y)
        local key = t.x .. "," .. t.y
        if id ~= 0 and not (BreakSkip[key] and os.clock() < BreakSkip[key]) then
            local it = ItemDB[id]
            if not (type(it) == "table" and (it.lock or it.area or it.vend or it.display)) then
                active[#active + 1] = { x = t.x, y = t.y, n = 0, id = id }
            end
        end
    end
    local gap = max(P.Config.BreakMs or 220, 200) / 1000
    while live() and #active > 0 do
        local a = table.remove(active, 1)
        local key = a.x .. "," .. a.y
        if fgIdAt(a.x, a.y) == a.id then
            local placed = PlacedAt[key]
            if placed then
                local age = os.clock() - placed
                if age < 0.32 then task.wait(0.32 - age) end -- game abaikan pukulan ke tile yang baru di-place
                PlacedAt[key] = nil
            end
            local cur = playerState()
            if not cur or cur.dead then break end
            if stateReaches(cur, a.x, a.y, R) then
                pcall(Refs.Punch, a.x, a.y, nil, nil)
                acted = true
                a.n = a.n + 1
                P.Status = ("Break %s (%d,%d)"):format(itemName(a.id), a.x, a.y)
                task.wait(gap)
                if fgIdAt(a.x, a.y) ~= a.id then
                    P.Broken = P.Broken + 1
                    task.wait((P.Config.AfterBreakMs or 250) / 1000)
                    takeAfterBreak(tiles)
                elseif a.n > 60 then
                    BreakSkip[key] = os.clock() + 30
                    P.Status = ("Pukulan tidak memecahkan (%d,%d), dilewati (akses lock?)"):format(a.x, a.y)
                else
                    active[#active + 1] = a
                end
            else
                BreakSkip[key] = os.clock() + 10 -- di luar jangkauan
            end
        elseif a.n > 0 then
            P.Broken = P.Broken + 1
            takeAfterBreak(tiles)
        end
    end
    if acted then forceTakeTiles(tiles, 1.5) end
    return acted
end

-- port collectTick/remoteTick referensi (mode Remote): selama fase break, thread terpisah memeriksa
-- daftar drop tiap 0.1 dtk dan langsung mengambil (paralel, maks 24 per tick) semua drop di area
-- tile grid (block / seed / gems) + non-gems di sekitar karakter (radius 3.2). Tidak menunggu putaran break.
local function startGridCollector(tiles)
    local token = {}
    P.GridCollect = token
    task.spawn(function()
        while P.GridCollect == token and live() do
            local ok, err = pcall(function()
                if not findDropList() then return end
                local s = playerState()
                if not s or s.dead then return end
                local cx, cy, now, n = s.x, s.y - 0.475, os.clock(), 0
                local list = Drops.list
                local inArea, blocked = 0, 0
                for i = #list, 1, -1 do
                    local d = list[i]
                    if type(d) == "table" and type(d.x) == "number" and type(d.y) == "number" and (d.n or 0) > 0
                        and not inDropZone(d) and inGridArea(d, tiles) then
                        inArea = inArea + 1
                        if d.armed == false or d.pending or d.display then blocked = blocked + 1 end
                    end
                    P.AreaInfo = ("drop di area grid: %d (terkunci: %d)"):format(inArea, blocked)
                    if type(d) == "table" and type(d.x) == "number" and type(d.y) == "number" and (d.n or 0) > 0
                        and not d.taking and not d.pending and not d.display and (d.armed ~= false or d.id == 112)
                        and not inDropZone(d) and not (DropFail[d.uid] and now < DropFail[d.uid]) then
                        local hit = inGridArea(d, tiles)
                        if not hit and d.id ~= 112 and abs(d.x - cx) <= 3.2 and abs(d.y - cy) <= 3.2 then hit = true end
                        if hit then
                            task.spawn(takeDrop, d)
                            n = n + 1
                            if n >= 24 then break end
                        end
                    end
                end
            end)
            if not ok then warn("[n4th-plant] collector: " .. tostring(err)) end
            task.wait(0.1)
        end
        if P.GridCollect == token then P.GridCollect = nil end
    end)
    return function() if P.GridCollect == token then P.GridCollect = nil end end
end

local function breakPhase()
    local ready, why = breakReady()
    if not ready then P.Status = "Fase break dilewati: " .. why return end
    if not hookInput() then P.Status = "WorldMenu.isDown tidak tersedia; fase break dilewati" return end
    local tiles = gridTiles()
    local t0, idle, homeFail, lastGf = os.clock(), 0, 0, nil
    local stopCollector = startGridCollector(tiles)
    P.Status = "Fase break: mulai"
    while live() and os.clock() - t0 < (P.Config.BreakMaxSec or 3600) do
        local blockId = pickBreakBlock()
        if not blockId then P.Status = "Fase break selesai: blok habis (stok titik drop juga habis)" break end
        local it = ItemDB[blockId]
        if type(it) == "table" and it.background then P.Status = "Fase break: block background tidak didukung" break end
        local gf = gridFilter(blockId, tiles)
        lastGf = gf
        if invCount(blockId) <= 0 then
            if refillFromDrop(blockId) <= 0 then
                P.Status = "Fase break selesai: stok di titik drop habis"
                break
            end
        end
        if not breakHome(live) then
            homeFail = homeFail + 1
            if homeFail >= 4 then P.Status = "Gagal balik ke posisi break; fase break dihentikan" break end
            task.wait(0.5)
        else
            homeFail = 0
            local acted = breakRound(blockId, tiles, gf)
            if live() and #matchDrops(gf, os.clock(), false) > 0 then
                collectLoop({ filter = gf, maxSec = 10, emptyRounds = 1, label = "Ambil drop grid" })
            end
            if acted then
                idle = 0
            else
                idle = idle + 1
                if idle >= 3 then P.Status = "Fase break berhenti: tile grid tidak bisa dipakai (terlalu jauh / terhalang)" break end
                task.wait(0.3)
            end
        end
    end
    -- sapu drop terakhir (seed hasil break) sebelum lanjut tanam
    if live() and lastGf then
        collectLoop({ filter = lastGf, maxSec = 8, emptyRounds = 2, label = "Ambil drop terakhir" })
    end
    stopCollector()
    releaseInput()
    Input.active = false
    MoveCond = live
end

-- bersihkan cache rute / skip setelah respawn
local function resetCaches()
    table.clear(Skip)
    table.clear(Tries)
    table.clear(BadEdge)
    table.clear(HSkip)
    table.clear(HTries)
    table.clear(CSkip)
    table.clear(CTry)
    table.clear(DropFail)
    table.clear(BreakSkip)
    Row.y, HRow.y, Reach = nil, nil, nil
end

-- beri waktu inventory terisi setelah respawn; true kalau ada seed untuk ditanam
local function waitSeedsAfterRespawn()
    task.wait(1.5)
    local stable = 0
    for _ = 1, 8 do
        if pickSeed() then stable = stable + 1 else stable = 0 end
        if stable >= 2 then break end
        task.wait(0.35)
    end
    return pickSeed() ~= nil
end

-- id blok yang tersedia (stok) di titik drop; nil kalau tidak ada. Dipakai cek saat START.
local function dropStockId()
    if not dropPointOk() or not findDropList() then return nil end
    local focusBlock = P.Config.SeedId and blockOfSeed(P.Config.SeedId) or nil
    for _, d in ipairs(Drops.list or {}) do
        if type(d) == "table" and d.id ~= 112 and (d.n or 0) > 0 and type(d.x) == "number"
            and type(d.y) == "number" and inDropZone(d) then
            local it = ItemDB[d.id]
            local isSeed = type(it) == "table" and it.kind == "seed"
            if not isSeed and (not focusBlock or d.id == focusBlock) then return d.id end
        end
    end
    return nil
end

local function step()
    local w = Refs.World
    local s = playerState()
    if not w or not s or s.dead then P.Status = "Menunggu karakter / world..." task.wait(0.3) return end

    -- cek sekali saat START: tidak ada pohon siap panen tapi ada blok di titik drop -> langsung fase break
    if P.StartCheck then
        P.StartCheck = false
        if P.Config.BreakPhase and breakReady() and s.grounded then
            if not Refs.Trees then findTreeRefs() end
            if Refs.Trees then
                local sx0, sy0 = startNode(s)
                local rowY = harvestScan(floor(s.x), floor(s.y - 0.475), sy0 * w.w + sx0)
                if not live() then return end
                local stock = (rowY == nil) and dropStockId() or nil
                if stock then
                    if not P.Config.SeedId then
                        -- mode Auto: daftarkan seed dari blok ini supaya harvestBlocks/pickBreakBlock mengenalinya
                        local it = ItemDB[stock + 1]
                        if type(it) == "table" and it.kind == "seed" and blockOfSeed(stock + 1) == stock then
                            P.Got[stock + 1] = true
                        end
                    end
                    P.Post = "BREAK"
                    P.Status = "Tidak ada pohon siap & ada blok di titik drop: langsung fase break"
                    return
                end
            end
        end
    end

    -- blok hasil panen hampir penuh: drop ke titik drop yang ditandai
    if dropDue() then
        if not s.grounded then task.wait(0.05) return end
        doDrop()
        return
    end
    if not dropPointOk() and os.clock() - (P.DropWarnAt or 0) > 30 and #dropList() > 0 then
        P.DropWarnAt = os.clock()
        P.Status = "Blok penuh tapi titik drop belum diatur (tekan Set titik drop)"
    end

    -- pasca panen: drop SEMUA blok hasil panen ke titik drop, lalu fase break (stok diambil lagi dari titik drop)
    if P.Post then
        if not s.grounded then task.wait(0.05) return end
        if P.Post == "DROP" then
            if dropPointOk() and os.clock() >= (P.DropOffUntil or 0) and #dropList(1) > 0 then
                doDrop(1)
                return
            end
            P.Post = "BREAK"
        end
        if P.Post == "BREAK" then
            breakPhase()
            P.Post = nil
            if live() then
                if waitSeedsAfterRespawn() then
                    P.Phase, emptyDone = "PLANT", false
                    P.Status = "Fase break selesai; lanjut tanam"
                else
                    P.Phase, emptyDone = "HARVEST", true -- tidak ada seed: tunggu di fase panen
                    P.Status = "Fase break selesai; belum ada seed, menunggu panen"
                end
            end
            return
        end
    end

    local id = pickSeed()
    if P.Phase == "PLANT" then
        if id then
            emptyDone = false
            if not s.grounded then task.wait(0.05) return end
            plantStep(s, id)
            return
        end
        -- Seed habis: respawn SATU KALI untuk mengambil stok berikutnya.
        if not emptyDone then
            emptyDone, lastRespawn = true, os.clock()
            P.Status = "Seed habis: respawn ke spawn point..."
            if respawnAndWait(live) then
                P.Respawns = P.Respawns + 1
                resetCaches()
                if waitSeedsAfterRespawn() then
                    emptyDone = false
                    P.Status = "Seed ditemukan setelah respawn; lanjut tanam"
                else
                    P.Phase = "HARVEST"
                    P.Status = "Stok seed habis; masuk mode menunggu harvest"
                    if not Refs.Trees then findTreeRefs() end
                end
            else
                P.Status = "Respawn gagal: " .. tostring(RespawnWhy or "tidak diketahui")
                task.wait(1)
            end
        else
            -- Jangan respawn berulang saat stok sudah benar-benar habis.
            P.Phase = "HARVEST"
        end
        return
    end
    if P.Phase == "HARVEST" then
        if not s.grounded then task.wait(0.1) return end
        -- catat drop yang sudah ada SEBELUM panen mulai (supaya drop lama tidak ikut diambil)
        if not Snap or Snap.world ~= w.name then takeSnap() end
        local r, left, nextReady = harvestStep(s)
        -- semua pohon seed fokus sudah terpanen (tidak ada yang siap maupun masih tumbuh):
        -- ambil dulu drop hasil panen sampai blok penuh, baru respawn.
        -- Pohon yang data waktunya tidak terbaca (nextReady nil) tidak ditunggu selamanya.
        local nothingToWait = (left == 0) or (nextReady == nil)
        local haveWork = P.Harvested > (P.HarvestMark or 0)
            or (P.Config.BreakPhase and dropPointOk() and os.clock() >= (P.DropOffUntil or 0) and #dropList(1) > 0)
        if r == "idle" and nothingToWait and haveWork then
            if P.Config.CollectFirst ~= false and not P.CollectDone then
                P.CollectDone = true
                collectHarvest()
                if not live() then return end
            end
            P.Status = "Semua pohon terpanen: respawn..."
            if respawnAndWait(live) then
                P.Respawns = P.Respawns + 1
                P.HarvestMark = P.Harvested
                P.CollectDone = false
                Snap = nil
                resetCaches()
                P.Post = P.Config.BreakPhase and "DROP" or nil
                if P.Post then
                    -- langsung jalan ke titik drop; ada / tidaknya seed ditentukan setelah fase break
                    P.Status = "Respawn selesai: jalan ke titik drop"
                elseif waitSeedsAfterRespawn() then
                    P.Phase, emptyDone = "PLANT", false
                    P.Status = "Respawn selesai; mulai siklus tanam"
                else
                    emptyDone = true -- stok kosong: jangan respawn lagi, tunggu di fase panen
                    P.Status = "Respawn selesai; belum ada seed, menunggu"
                end
            else
                P.Status = "Respawn gagal: " .. tostring(RespawnWhy or "tidak diketahui")
                task.wait(1)
            end
        end
        return
    end
end

function P.Start()
    if P.Running then return end
    if not Refs.World then P.Status = "Data game belum siap" return end
    P.Running, emptyDone = true, false
    Snap, P.CollectDone = nil, false
    P.StartCheck = true
    task.spawn(function()
        while live() do
            local ok, err = pcall(step)
            if not ok then P.Status = "Error: " .. tostring(err):sub(1, 120) warn("[n4th-plant] " .. tostring(err)) task.wait(1) end
        end
        releaseInput()
        Input.active = false
        if alive() then P.Status = "Berhenti" end
    end)
end

function P.Stop() P.Running = false end

---------------------------------------------------------------------
-- GITHUB AUTO UPDATE
---------------------------------------------------------------------
local function fetchLatestScript()
    local ok, source = pcall(function()
        return game:HttpGet(UPDATE_URL)
    end)
    if not ok or type(source) ~= "string" or #source < 100 then
        return false, "Gagal mengambil script dari GitHub"
    end
    local remoteVersion = source:match('N4TH_VERSION%s*=%s*"([%w%.%-_]+)"')
        or source:match("N4TH_VERSION%s*=%s*'([%w%.%-_]+)'")
    if not remoteVersion then
        return false, "Versi tidak ditemukan di file GitHub"
    end
    if remoteVersion == N4TH_VERSION then
        return true, "Sudah versi terbaru (" .. remoteVersion .. ")", false
    end
    local compiler = loadstring or load
    if type(compiler) ~= "function" then return false, "loadstring tidak tersedia" end
    local chunk, compileErr = compiler(source)
    if type(chunk) ~= "function" then
        return false, "Compile gagal: " .. tostring(compileErr)
    end
    P.UpdateStatus = "Memasang versi " .. remoteVersion .. "..."
    P.Stop()
    task.wait(0.15)
    local ran, runErr = pcall(chunk)
    if not ran then return false, "Eksekusi update gagal: " .. tostring(runErr) end
    return true, "Update dijalankan: " .. remoteVersion, true
end

---------------------------------------------------------------------
-- UI KECIL
---------------------------------------------------------------------
local Gui
function P.Cleanup()
    P.Running = false
    releaseInput()
    Input.active = false
    unhookInput()
    if G.N4TH_Plant == P then G.N4TH_Plant = nil end
    if Gui then pcall(function() Gui:Destroy() end) end
end

local function buildUI()
    local parent = (type(gethui) == "function" and gethui()) or PlayerGui
    Gui = Instance.new("ScreenGui")
    Gui.Name = "n4thPlant"
    Gui.ResetOnSpawn = false
    Gui.Parent = parent
    local f = Instance.new("Frame")
    f.Size, f.Position = UDim2.fromOffset(246, 468), UDim2.new(0, 12, 0.5, -234)
    f.BackgroundColor3, f.BorderSizePixel = Color3.fromRGB(24, 24, 30), 0
    f.Active, f.Draggable = true, true
    f.Parent = Gui
    Instance.new("UICorner", f).CornerRadius = UDim.new(0, 8)
    local title = Instance.new("TextLabel")
    title.Size, title.Position = UDim2.new(1, -12, 0, 22), UDim2.fromOffset(8, 4)
    title.BackgroundTransparency, title.TextXAlignment = 1, Enum.TextXAlignment.Left
    title.Font, title.TextSize, title.TextColor3 = Enum.Font.GothamBold, 14, Color3.new(1, 1, 1)
    title.Text, title.Parent = "n4th | Auto Plant", f
    local versionLabel = Instance.new("TextLabel")
    versionLabel.Size, versionLabel.Position = UDim2.new(1, -16, 0, 16), UDim2.fromOffset(8, 25)
    versionLabel.BackgroundTransparency = 1
    versionLabel.Font, versionLabel.TextSize = Enum.Font.Gotham, 10
    versionLabel.TextColor3, versionLabel.TextXAlignment = Color3.fromRGB(150, 160, 175), Enum.TextXAlignment.Left
    versionLabel.Text, versionLabel.Parent = "VERSION " .. N4TH_VERSION, f
    local btn = Instance.new("TextButton")
    btn.Size, btn.Position = UDim2.new(1, -16, 0, 28), UDim2.fromOffset(8, 44)
    btn.BackgroundColor3, btn.BorderSizePixel = Color3.fromRGB(46, 160, 90), 0
    btn.Font, btn.TextSize, btn.TextColor3 = Enum.Font.GothamBold, 14, Color3.new(1, 1, 1)
    btn.Text, btn.Parent = "START", f
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)
    local info = Instance.new("TextLabel")
    -- pilihan tanah: [Filter] [Dirt] [Wood]
    local function toggle(text, key, x, w)
        local b = Instance.new("TextButton")
        b.Size, b.Position = UDim2.fromOffset(w, 24), UDim2.fromOffset(x, 77)
        b.BorderSizePixel, b.Font, b.TextSize = 0, Enum.Font.GothamBold, 12
        b.TextColor3, b.Parent = Color3.new(1, 1, 1), f
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
        local function paint()
            local on = P.Config[key]
            b.Text = text .. (on and ": ON" or ": OFF")
            b.BackgroundColor3 = on and Color3.fromRGB(60, 110, 190) or Color3.fromRGB(70, 70, 80)
        end
        b.MouseButton1Click:Connect(function() P.Config[key] = not P.Config[key] paint() end)
        paint()
    end
    toggle("Hanya tanah", "GroundFilter", 8, 100)
    toggle("Dirt", "PlantDirt", 112, 54)
    toggle("Wood", "PlantWood", 170, 52)
    -- pilih seed: klik untuk ganti (Auto -> seed di inventori satu per satu)
    local seedBtn = Instance.new("TextButton")
    seedBtn.Size, seedBtn.Position = UDim2.new(1, -16, 0, 25), UDim2.fromOffset(8, 107)
    seedBtn.BackgroundColor3, seedBtn.BorderSizePixel = Color3.fromRGB(70, 70, 80), 0
    seedBtn.Font, seedBtn.TextSize, seedBtn.TextColor3 = Enum.Font.GothamBold, 12, Color3.new(1, 1, 1)
    seedBtn.Text, seedBtn.Parent = "Seed: Auto", f
    Instance.new("UICorner", seedBtn).CornerRadius = UDim.new(0, 6)
    seedBtn.MouseButton1Click:Connect(function()
        local ids = P.seedList()
        local cur = P.Config.SeedId
        local nextId, found = nil, (cur == nil)
        if cur == nil then
            nextId = ids[1]               -- Auto -> seed pertama
        else
            for i, id in ipairs(ids) do
                if id == cur then found = true nextId = ids[i + 1] break end
            end
            if not found then nextId = ids[1] end  -- seed pilihan sudah habis dari daftar -> mulai ulang
        end
        P.Config.SeedId = nextId          -- lewat seed terakhir -> kembali ke Auto (nil)
    end)
    -- titik drop blok hasil panen: berdiri di tempatnya lalu klik (klik kanan = hapus)
    local dropBtn = Instance.new("TextButton")
    dropBtn.Size, dropBtn.Position = UDim2.new(1, -16, 0, 25), UDim2.fromOffset(8, 138)
    dropBtn.BackgroundColor3, dropBtn.BorderSizePixel = Color3.fromRGB(150, 110, 40), 0
    dropBtn.Font, dropBtn.TextSize, dropBtn.TextColor3 = Enum.Font.GothamBold, 12, Color3.new(1, 1, 1)
    dropBtn.Text, dropBtn.Parent = "Set titik drop (posisi ini)", f
    Instance.new("UICorner", dropBtn).CornerRadius = UDim.new(0, 6)
    dropBtn.MouseButton1Click:Connect(function()
        if P.Marking then return end
        P.Marking = true
        task.spawn(function()
            local okm, errm = pcall(markDropPoint)
            P.Marking = false
            if not okm then P.Status = "Error tandai titik drop: " .. tostring(errm):sub(1, 100) end
        end)
    end)
    dropBtn.MouseButton2Click:Connect(function()
        P.DropPoint, G.N4TH_PlantDrop = nil, nil
        P.Status = "Titik drop dihapus"
    end)
    -- posisi break (fase break): berdiri di tempat break lalu klik (klik kanan = hapus)
    local breakBtn = Instance.new("TextButton")
    breakBtn.Size, breakBtn.Position = UDim2.new(1, -16, 0, 25), UDim2.fromOffset(8, 169)
    breakBtn.BackgroundColor3, breakBtn.BorderSizePixel = Color3.fromRGB(60, 130, 130), 0
    breakBtn.Font, breakBtn.TextSize, breakBtn.TextColor3 = Enum.Font.GothamBold, 12, Color3.new(1, 1, 1)
    breakBtn.Text, breakBtn.Parent = "Set posisi break (posisi ini)", f
    Instance.new("UICorner", breakBtn).CornerRadius = UDim.new(0, 6)
    breakBtn.MouseButton1Click:Connect(function()
        if P.Marking then return end
        P.Marking = true
        task.spawn(function()
            local okm, errm = pcall(markBreakPoint)
            P.Marking = false
            if not okm then P.Status = "Error tandai posisi break: " .. tostring(errm):sub(1, 100) end
        end)
    end)
    breakBtn.MouseButton2Click:Connect(function()
        P.BreakPoint, G.N4TH_PlantBreak = nil, nil
        P.Status = "Posisi break dihapus"
    end)
    -- grid tile break: 5x5 di sekitar posisi break (P = posisi karakter), klik untuk pilih / batal
    local gridPaint = {}
    for dy = -2, 2 do
        for dx = -2, 2 do
            local cell = Instance.new("TextButton")
            cell.Size = UDim2.fromOffset(20, 20)
            cell.Position = UDim2.fromOffset(8 + (dx + 2) * 22, 200 + (dy + 2) * 22)
            cell.BorderSizePixel, cell.Font, cell.TextSize = 0, Enum.Font.GothamBold, 11
            cell.TextColor3, cell.Parent = Color3.new(1, 1, 1), f
            if dx == 0 and dy == 0 then
                cell.Text, cell.AutoButtonColor = "P", false
                cell.BackgroundColor3 = Color3.fromRGB(150, 110, 40)
            else
                local key = dx .. "," .. dy
                cell.Text = ""
                local function paint()
                    cell.BackgroundColor3 = P.Grid[key] and Color3.fromRGB(60, 110, 190) or Color3.fromRGB(55, 55, 65)
                end
                cell.MouseButton1Click:Connect(function()
                    P.Grid[key] = (not P.Grid[key]) or nil
                    paint()
                end)
                gridPaint[#gridPaint + 1] = paint
                paint()
            end
        end
    end
    local function sideButton(text, y, color, cb)
        local b = Instance.new("TextButton")
        b.Size, b.Position = UDim2.fromOffset(112, 24), UDim2.fromOffset(126, y)
        b.BackgroundColor3, b.BorderSizePixel = color, 0
        b.Font, b.TextSize, b.TextColor3 = Enum.Font.GothamBold, 11, Color3.new(1, 1, 1)
        b.Text, b.Parent = text, f
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 6)
        b.MouseButton1Click:Connect(function() cb(b) end)
        return b
    end
    local phaseBtn
    local function paintPhase()
        local on = P.Config.BreakPhase
        phaseBtn.Text = "Fase break: " .. (on and "ON" or "OFF")
        phaseBtn.BackgroundColor3 = on and Color3.fromRGB(60, 110, 190) or Color3.fromRGB(70, 70, 80)
    end
    phaseBtn = sideButton("Fase break", 200, Color3.fromRGB(60, 110, 190), function()
        P.Config.BreakPhase = not P.Config.BreakPhase
        paintPhase()
    end)
    paintPhase()
    sideButton("Reset grid", 229, Color3.fromRGB(120, 70, 70), function()
        table.clear(P.Grid)
        for _, paint in ipairs(gridPaint) do paint() end
    end)
    local gridInfo = Instance.new("TextLabel")
    gridInfo.Size, gridInfo.Position = UDim2.fromOffset(112, 54), UDim2.fromOffset(126, 258)
    gridInfo.BackgroundTransparency, gridInfo.TextXAlignment, gridInfo.TextYAlignment = 1, Enum.TextXAlignment.Left, Enum.TextYAlignment.Top
    gridInfo.Font, gridInfo.TextSize, gridInfo.TextColor3, gridInfo.TextWrapped = Enum.Font.Gotham, 11, Color3.fromRGB(170, 175, 190), true
    gridInfo.Text, gridInfo.Parent = "", f
    local updateBtn = Instance.new("TextButton")
    updateBtn.Size, updateBtn.Position = UDim2.new(1, -16, 0, 25), UDim2.fromOffset(8, 315)
    updateBtn.BackgroundColor3, updateBtn.BorderSizePixel = Color3.fromRGB(65, 95, 150), 0
    updateBtn.Font, updateBtn.TextSize, updateBtn.TextColor3 = Enum.Font.GothamBold, 12, Color3.new(1, 1, 1)
    updateBtn.Text, updateBtn.Parent = "REFRESH / UPDATE GITHUB", f
    Instance.new("UICorner", updateBtn).CornerRadius = UDim.new(0, 6)
    updateBtn.MouseButton1Click:Connect(function()
        if updateBtn:GetAttribute("Busy") then return end
        updateBtn:SetAttribute("Busy", true)
        updateBtn.Text = "CHECKING GITHUB..."
        P.UpdateStatus = "Memeriksa GitHub..."
        task.spawn(function()
            local okUpdate, message, restarted = fetchLatestScript()
            if not restarted then
                P.UpdateStatus = message
                updateBtn.Text = "REFRESH / UPDATE GITHUB"
                updateBtn:SetAttribute("Busy", false)
            end
            if not okUpdate then warn("[n4th-plant] " .. tostring(message)) end
        end)
    end)
    info.Size, info.Position = UDim2.new(1, -16, 0, 112), UDim2.fromOffset(8, 346)
    info.BackgroundTransparency, info.TextXAlignment, info.TextYAlignment = 1, Enum.TextXAlignment.Left, Enum.TextYAlignment.Top
    info.Font, info.TextSize, info.TextColor3, info.TextWrapped = Enum.Font.Gotham, 12, Color3.fromRGB(200, 200, 210), true
    info.Text, info.Parent = "-", f
    btn.MouseButton1Click:Connect(function()
        if P.Running then P.Stop() else P.Start() end
    end)
    task.spawn(function()
        while alive() and Gui and Gui.Parent do
            btn.Text = P.Running and "STOP" or "START"
            btn.BackgroundColor3 = P.Running and Color3.fromRGB(200, 70, 70) or Color3.fromRGB(46, 160, 90)
            local sid = P.Config.SeedId
            seedBtn.Text = sid and ("Seed: %s x%d"):format(itemName(sid), invCount(sid)) or "Seed: Auto (klik untuk pilih)"
            local bid = blockOfSeed(sid)
            local blk = bid and (("%s x%d/%d"):format(itemName(bid), invCount(bid), P.Config.DropAt)) or "-"
            dropBtn.Text = dropPointOk() and ("Titik drop (%d,%d) hadap %s - klik: ganti"):format(P.DropPoint.x, P.DropPoint.y, (P.DropPoint.face or 1) < 0 and "kiri" or "kanan") or "Set titik drop (posisi + arah hadap)"
            breakBtn.Text = (type(P.BreakPoint) == "table") and ("Posisi break (%d,%d) - klik: ganti"):format(P.BreakPoint.x, P.BreakPoint.y) or "Set posisi break (posisi ini)"
            local gridN = 0
            for _ in pairs(P.Grid) do gridN = gridN + 1 end
            gridInfo.Text = ("Tile grid: %d\nBreak: %d\nPlace: %d"):format(gridN, P.Broken, P.Placed)
            info.Text = ("%s\nMode: %s\nTanam: %d | Panen: %d | Respawn: %d\nBlok: %s | di-drop: %d | diambil: %d\nCollect gagal: %d %s\n%s\nUpdate: %s"):format(P.Status, P.Post or P.Phase, P.Planted, P.Harvested, P.Respawns, blk, P.Dropped, P.Collected, P.CollectFail or 0, P.CollectInfo or "", P.AreaInfo or "", P.UpdateStatus)
            task.wait(0.25)
        end
    end)
end

---------------------------------------------------------------------
-- INIT
---------------------------------------------------------------------
P.Status = "Mencari data game..."
buildUI()
local ok, res = pcall(scanGame)
if not ok or not res then
    local missing = {}
    for _, k in ipairs({ "World", "Inv", "State", "Menu", "Hud", "SetTile", "Net" }) do
        if not Refs[k] then missing[#missing + 1] = k end
    end
    if next(ItemDB) == nil then missing[#missing + 1] = "ItemDB" end
    P.Status = "Data belum lengkap: " .. table.concat(missing, ", ")
    warn("[n4th-plant] scan: " .. tostring(ok and res or ("error " .. tostring(res))) .. " | kurang: " .. table.concat(missing, ", "))
else
    pcall(findTreeRefs)
    P.Status = Refs.Punch and "Siap. Tekan START" or "Siap tanam; fungsi panen belum terbaca"
    print(("[n4th-plant] siap | World=%s Inv=%s State=%s Menu=%s Hud=%s SetTile=%s Net=%s ItemDB=%s"):format(
        tostring(Refs.World ~= nil), tostring(Refs.Inv ~= nil), tostring(Refs.State ~= nil), tostring(Refs.Menu ~= nil),
        tostring(Refs.Hud ~= nil), tostring(Refs.SetTile ~= nil), tostring(Refs.Net ~= nil), tostring(next(ItemDB) ~= nil)))
    if P.Config.AutoStart then P.Start() end
end
