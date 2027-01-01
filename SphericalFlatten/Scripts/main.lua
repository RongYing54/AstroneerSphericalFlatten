-- SphericalFlatten v0.9.0 loader
-- The original script is split into main.part1.lua / main.part2.lua / main.part3.lua
-- (for GitHub web upload). This loader concatenates them byte-for-byte and runs the
-- combined chunk under the real main.lua source name, so ResolveModDir() still works.
local function ResolveScriptsDir()
    local ok, info = pcall(debug.getinfo, 1, "S")
    if ok and info and type(info.source) == "string" then
        local src = info.source
        if src:sub(1, 1) == "@" then src = src:sub(2) end
        src = src:gsub("/", "\\")
        local dir = src:match("^(.*\\)[^\\]+$")
        if dir then return dir end
    end
    return "ue4ss\\Mods\\SphericalFlatten\\Scripts"
end

local dir = ResolveScriptsDir()
local chunks = {}
for i = 1, 3 do
    local path = dir .. "\\main.part" .. i .. ".lua"
    local f, err = io.open(path, "rb")
    if not f then
        error("SphericalFlatten: cannot open " .. path .. ": " .. tostring(err))
    end
    chunks[i] = f:read("*a")
    f:close()
end

local code = table.concat(chunks)
local chunk, err = load(code, "@" .. dir .. "\\main.lua")
if not chunk then
    error("SphericalFlatten: load error: " .. tostring(err))
end
return chunk()
