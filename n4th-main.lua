-- NVMX Detektor Pintu v1.0 : mencatat semua ProximityPrompt di Police Station
local genv = (getgenv and getgenv()) or _G
if genv.NVMXDoorStop then pcall(genv.NVMXDoorStop) end

local Players = game:GetService("Players")
local PPS = game:GetService("ProximityPromptService")
local lp = Players.LocalPlayer
local MARGIN = 12
local alive, conns = true, {}

local parent
pcall(function() if gethui then parent = gethui() end end)
parent = parent or lp:WaitForChild("PlayerGui")
local gui = Instance.new("ScreenGui")
gui.Name, gui.ResetOnSpawn, gui.Parent = "NVMXDoor", false, parent

local function mk(class, y, h, text)
    local o = Instance.new(class)
    o.Position, o.Size = UDim2.new(0, 20, 0.2, y), UDim2.fromOffset(280, h)
    o.BackgroundColor3, o.TextColor3 = Color3.fromRGB(30, 30, 36), Color3.new(1, 1, 1)
    o.BorderSizePixel, o.Font, o.TextSize, o.TextWrapped = 0, Enum.Font.GothamBold, 12, true
    o.Text, o.Parent = text, gui
    return o
end
local scanBtn = mk("TextButton", 0, 30, "SCAN ULANG & SALIN")
local closeBtn = mk("TextButton", 34, 24, "TUTUP")
local info = mk("TextLabel", 62, 90, "memulai...")

local function norm(s) return (string.lower(s):gsub("[%s_%-]", "")) end

local function bounds(obj)
    local mn, mx
    for _, p in ipairs(obj:GetDescendants()) do
        if p:IsA("BasePart") then
            local lo, hi = p.Position - p.Size / 2, p.Position + p.Size / 2
            mn = mn and Vector3.new(math.min(mn.X, lo.X), math.min(mn.Y, lo.Y), math.min(mn.Z, lo.Z)) or lo
            mx = mx and Vector3.new(math.max(mx.X, hi.X), math.max(mx.Y, hi.Y), math.max(mx.Z, hi.Z)) or hi
        end
    end
    return mn, mx
end

local function policeArea()
    local bestScore, bMin, bMax, name
    for _, d in ipairs(workspace:GetDescendants()) do
        if (d:IsA("Model") or d:IsA("Folder")) and norm(d.Name):find("police", 1, true) then
            local mn, mx = bounds(d)
            if mn then
                local s = mx - mn
                local score = s.X * s.Y * s.Z * (norm(d.Name):find("station", 1, true) and 10 or 1)
                if not bestScore or score > bestScore then
                    bestScore, bMin, bMax, name = score, mn, mx, d:GetFullName()
                end
            end
        end
    end
    return bMin, bMax, name
end

local function posOf(prompt)
    local p = prompt.Parent
    if not p then return nil end
    if p:IsA("Attachment") then return p.WorldPosition end
    if p:IsA("BasePart") then return p.Position end
    if p:IsA("Model") then return p:GetPivot().Position end
end

local function v(p) return p and string.format("(%.1f, %.1f, %.1f)", p.X, p.Y, p.Z) or "?" end

-- model pintu = leluhur bernama door/pintu, kalau tidak ada pakai model terdekat
local function doorModel(prompt)
    local a = prompt.Parent
    while a and a ~= workspace do
        if a:IsA("Model") and (norm(a.Name):find("door") or norm(a.Name):find("pintu")) then return a end
        a = a.Parent
    end
    return prompt:FindFirstAncestorOfClass("Model")
end

local function describe(prompt)
    local pos = posOf(prompt)
    local line = string.format("%s\n  Action='%s' Object='%s' Hold=%.2f Key=%s Enabled=%s MaxDist=%.1f LoS=%s\n  posisi=%s induk=%s [%s]",
        prompt:GetFullName(), prompt.ActionText, prompt.ObjectText, prompt.HoldDuration,
        prompt.KeyboardKeyCode.Name, tostring(prompt.Enabled), prompt.MaxActivationDistance,
        tostring(prompt.RequiresLineOfSight), v(pos),
        prompt.Parent and prompt.Parent.Name or "?", prompt.Parent and prompt.Parent.ClassName or "?")
    local m = doorModel(prompt)
    if m and pos then
        local cf = m:GetBoundingBox()
        local d = pos - cf.Position
        line = line .. string.format("\n  pintu=%s tengah=%s jarak dari tengah=%.1f (%s)",
            m.Name, v(cf.Position), Vector3.new(d.X, 0, d.Z).Magnitude,
            Vector3.new(d.X, 0, d.Z).Magnitude < 1 and "TENGAH" or "SAMPING/GAGANG")
    end
    return line
end

local list, events, areaText = {}, {}, ""

local function copy()
    local text = "NVMX Detektor Pintu v1.0\n" .. areaText
        .. "\n\n== DAFTAR PROMPT ==\n" .. table.concat(list, "\n")
        .. "\n\n== MUNCUL / BERUBAH ==\n" .. table.concat(events, "\n")
    local ok = pcall(function() (setclipboard or toclipboard)(text) end)
    pcall(function() writefile("nvmx_pintu.txt", text) end)
    info.Text = "Prompt di Police: " .. #list .. " | kejadian: " .. #events
        .. (ok and "\nTersalin ke clipboard" or "\nClipboard gagal, buka file nvmx_pintu.txt")
end

local mn, mx
local function inArea(p)
    return p and mn and p.X >= mn.X - MARGIN and p.X <= mx.X + MARGIN
        and p.Y >= mn.Y - MARGIN and p.Y <= mx.Y + MARGIN
        and p.Z >= mn.Z - MARGIN and p.Z <= mx.Z + MARGIN
end

local function scan()
    local name
    mn, mx, name = policeArea()
    list = {}
    if not mn then
        areaText = "Police Station TIDAK ditemukan (masuk town dulu)"
        info.Text = areaText
        return
    end
    areaText = "Area: " .. name .. " " .. v(mn) .. " s/d " .. v(mx)
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("ProximityPrompt") and inArea(posOf(d)) then
            list[#list + 1] = (#list + 1) .. ". " .. describe(d)
        end
    end
    copy()
end

local seen = {}
local function event(kind, prompt)
    if not inArea(posOf(prompt)) then return end
    local text = kind .. ": " .. describe(prompt)
    if seen[text] then return end
    seen[text] = true
    events[#events + 1] = text
    print("[NVMX pintu] " .. text)
    copy()
end

conns[1] = PPS.PromptShown:Connect(function(p) event("MUNCUL DI LAYAR", p) end)
conns[2] = PPS.PromptTriggered:Connect(function(p, who)
    if who == lp then task.wait(0.5) event("SETELAH DIPICU", p) end
end)

local function stop()
    alive = false
    for _, c in ipairs(conns) do c:Disconnect() end
    gui:Destroy()
end
genv.NVMXDoorStop = stop
closeBtn.MouseButton1Click:Connect(stop)
scanBtn.MouseButton1Click:Connect(scan)
scan()
