-- SphericalFlatten: 《Astroneer（异星探险家）》连续等高球面整平插件
-- 目标版本: 1.47.12.0 Shipping (UE 4.27) / UE4SS v4.0.0
-- 运行方式: 支持单人 / 联机房主 / 联机客机本地加载（仅房主安装时队友零安装亦可见同步地形），不修改游戏资源包与存档格式。
--
-- 默认热键（可在上层目录 config.lua 中自定义）:
--   Insert (INS)  开关连续等高球面整平（默认关闭）
--   Home          锁定/解锁当前基准海拔半径 R
--   (可选)        可在 config.lua 中调整 consumeSoil 开关免土壤模式，或为 soilToggleKey 绑定切换热键
--   Ctrl+R        UE4SS 热重载 Lua 脚本（需在 UE4SS-settings.ini 开启 EnableHotReloadSystem = 1）

local MOD_NAME = "SphericalFlatten"
local MOD_VERSION = "0.9.0"

-- 客机联机 RPC 节流间隔（约 30Hz）、跨星球安全熔断阈值（100m = 10000cm）与日志轮转阈值（512KB）
local CLIENT_SUBMIT_INTERVAL = 0.033
local MAX_ALTITUDE_DELTA_CM = 10000.0
local MAX_LOG_SIZE_BYTES = 512 * 1024

-- 从 Astro-Win64-Shipping.exe 静态提取确认的官方 EAstroColor 枚举值
local ASTRO_COLOR = {
    AstroBlue    = 3,
    SilverGray   = 9,
    GoldenYellow = 10,
    AlertRed     = 11,
    GoGreen      = 12,
    SafetyOrange = 14,
    OxygenBlue   = 15,
}

-- 从 Astro-Win64-Shipping.exe 提取的官方原生 UI Wwise 音效事件名
local ASTRO_SOUND = {
    Enable  = "play_ui_compass_open",
    Disable = "play_ui_compass_close",
    Lock    = "play_ui_compass_nav_add",
    Unlock  = "play_ui_compass_nav_remove",
    Alert   = "play_sym_failed",
}

-- 顶部单次加载 UEHelpers，避免热路径反复 require
local UEHelpers = nil
do
    local okH, mod = pcall(require, "UEHelpers")
    if okH and mod then
        UEHelpers = mod
    end
end

-- 前向声明（供 GetPlanetCenter / HandlePlanetChange 在切换星球时安全更新提示）
local ShowNativeToast
local ShowLocalizedToast

-- 动态定位 Mod 根目录，确保日志文件稳定落在 ue4ss/Mods/SphericalFlatten/ 下
local function ResolveModDir()
    local ok, info = pcall(debug.getinfo, 1, "S")
    if ok and info and type(info.source) == "string" then
        local src = info.source
        if src:sub(1, 1) == "@" then
            src = src:sub(2)
        end
        src = src:gsub("/", "\\")
        local scriptsDir = src:match("^(.*\\)[^\\]+$")
        if scriptsDir then
            local modDir = scriptsDir:match("^(.*\\)[Ss]cripts\\$")
            if modDir then
                return modDir
            end
            return scriptsDir
        end
    end
    return "ue4ss\\Mods\\SphericalFlatten\\"
end

local MOD_DIR = ResolveModDir()
local LOG_PATH = MOD_DIR .. "SphericalFlatten.log"
local CONFIG_PATH = MOD_DIR .. "config.lua"

-- 默认用户配置（5 项极简参数）
local DEFAULT_CONFIG = {
    language = "auto",
    toggleKey = "INS",
    lockRadiusKey = "HOME",
    consumeSoil = true,
    soilToggleKey = "",
}

-- 运行时生效配置（由 LoadUserConfig 在纯 Lua 阶段填充，不触碰 UE UObject）
local Config = {
    language = DEFAULT_CONFIG.language,
    toggleKeyName = DEFAULT_CONFIG.toggleKey,
    toggleKeyDisplay = "Insert",
    toggleKeyCode = nil,
    lockRadiusKeyName = DEFAULT_CONFIG.lockRadiusKey,
    lockRadiusKeyDisplay = "Home",
    lockRadiusKeyCode = nil,
    consumeSoil = DEFAULT_CONFIG.consumeSoil,
    soilToggleKeyName = DEFAULT_CONFIG.soilToggleKey,
    soilToggleKeyDisplay = "Disabled",
    soilToggleKeyCode = nil,
    warnings = {},
}

-- 全局状态（使用表收拢，便于热重载时清晰重置）
local State = {
    enabled = false,           -- Insert 总开关
    consumeSoil = DEFAULT_CONFIG.consumeSoil, -- 是否遵循原版泥土消耗与收集
    radiusLocked = false,      -- Home 是否锁定基准海拔
    lockedRadius = nil,        -- 锁定的球心距离 R（厘米，UE 单位）
    strokeRadius = nil,        -- 单笔划临时基准半径 R
    lastDeformClock = 0,       -- 上次整平调用的 os.clock()，用于未锁高时超时自动新起笔划
    lastAimLocation = nil,     -- 最近一次采集到的地形工具目标点 {X, Y, Z}
    lastAimClock = 0,          -- 最近目标点时间戳
    lastPlanetCenter = nil,        -- 最近缓存的球心 {X, Y, Z}
    lastPlanetName = nil,          -- 最近所在星球名称
    brushMaterialStale = false,    -- 跨星球/切档后暂不信任旧星球残留的 BrushMaterialIndex，待原版操作刷新后恢复
    lastPlanetScanClock = -10,     -- GetPlanetCenter 兜底 FindAllOf 冷却时间戳（0.5s）
    inSelfDeformCall = false,      -- 主动调用 DoDeformation / ServerDoDeformation 重入守卫
    sawServerRpcInThisCall = false, -- 客机预测时检测游戏内部是否已自动发送 ServerDoDeformation
    lastClientSubmitClock = 0,     -- 客机 30Hz 节流时间戳
    lastFuseWarnClock = 0,         -- 100m 熔断警告限频时间戳
    lastErrorLogClock = -10,       -- 主动变形失败日志限频时间戳（2.0s）
    cachedPC = nil,                -- O(1) 缓存的本地 PlayerController（每次使用前 IsValid 校验）
    cachedGameState = nil,         -- O(1) 缓存的 AstroGameState（每次使用前 IsValid 校验）
    lastGameStateName = nil,       -- 上次观测到的 GameState 全名（无 NotifyOnNewObject 检测切档）
    gameStateWasInvalidated = false, -- 旧 GameState 失效标记（重建后自动重置星球与锁高状态）
    deformStructInspected = false, -- 是否已经检查过 /Script/Terrain2.DeformationParamsT2 字段结构
    deformStructFields = {},       -- 字段名 -> 类型名映射（仅填充真实存在的字段，防 UE4SS 报错）
    deformStructFieldCount = 0,    -- 探测到的真实字段数量
    instigatorTargetClass = nil,   -- 反射探测到的 Instigator 目标类（区分 AActor vs UDeformEventReceiver）
    deformSeq = 0,                 -- 主动调用 DoDeformation 的递增序列号
    lastActiveDeformClock = 0,     -- 上次主动调用 DoDeformation 的时间戳（用于估算 dt）
    activeDeformLogCount = 0,      -- 调试计数：记录前 10 次主动 DoDeformation 调用详情
    lastKeyClock = {},             -- 热键防抖时间戳表（250ms）
    hooksRegistered = {},          -- 已成功注册的 Hook 映射表
    toastStatics = nil,            -- 缓存 /Script/Astro.Default__AstroNotificationStatics
    toastDbProbed = false,         -- 是否已探查过 AstroNotificationDatabase 图标
    toastDefaultIcon = nil,        -- 从通知数据库借用的现成合法图标 UObject（可选）
    toastLogCount = 0,             -- 调试计数：记录前 10 次原生 Toast 发送状态
    i18nLib = nil,                 -- 缓存 /Script/Engine.Default__KismetInternationalizationLibrary
    lastDetectedLang = nil,        -- 上次自动探测到的游戏语言（"zh" / "en"）
}

-- 从可执行文件静态提取确认的 EDeformType 枚举值
local DEFORM_TYPE_NAMES = {
    [0]  = "Subtract",
    [1]  = "Add",
    [2]  = "Flatten",
    [3]  = "ColorPick",
    [4]  = "ColorPaint",
    [5]  = "CountCreative",
    [6]  = "Crater",
    [7]  = "FlattenSubtractOnly",
    [8]  = "FlattenAddOnly",
    [9]  = "TrueFlatStamp",
    [10] = "PlatformSurface",
    [11] = "RevertModifications",
    [12] = "ClearDecorators",
    [13] = "Count",
}

local FLATTEN_OPS = {
    [2] = true, -- EDeformType::Flatten
    [7] = true, -- EDeformType::FlattenSubtractOnly
    [8] = true, -- EDeformType::FlattenAddOnly
}

local STROKE_IDLE_RESET_SEC = 0.65

-- ============================================================
-- 日志工具
-- ============================================================
-- 日志超过阈值时自动轮转为 .old，避免无限追加
local function RotateLogIfNeeded()
    pcall(function()
        local f = io.open(LOG_PATH, "rb")
        if not f then return end
        local size = f:seek("end")
        f:close()
        if type(size) == "number" and size > MAX_LOG_SIZE_BYTES then
            local oldPath = LOG_PATH .. ".old"
            pcall(os.remove, oldPath)
            pcall(os.rename, LOG_PATH, oldPath)
        end
    end)
end

local function AppendFile(path, line)
    local ok, f = pcall(io.open, path, "a")
    if ok and f then
        f:write(line, "\n")
        f:close()
    end
end

local function Log(msg, consoleMsg)
    local ts = os.date("%Y-%m-%d %H:%M:%S")
    local fileLine = string.format("[%s] [%s] %s", ts, MOD_NAME, tostring(msg))
    AppendFile(LOG_PATH, fileLine)
    -- 控制台输出使用 ASCII 文本以防 Windows 代码页乱码
    print(string.format("[%s] %s\n", MOD_NAME, tostring(consoleMsg or msg)))
end

-- ============================================================
-- 用户配置加载（纯 Lua，兼容 UTF-8 BOM + 沙箱隔离）
-- ============================================================
local KEY_ALIASES = {
    INSERT = "INS",
    DELETE = "DEL",
    PAGEUP = "PAGE_UP",
    PGUP = "PAGE_UP",
    PRIOR = "PAGE_UP",
    PAGEDOWN = "PAGE_DOWN",
    PGDN = "PAGE_DOWN",
    NEXT = "PAGE_DOWN",
    ENTER = "RETURN",
    ESC = "ESCAPE",
    CAPSLOCK = "CAPS_LOCK",
    NUMLOCK = "NUM_LOCK",
    SCROLLLOCK = "SCROLL_LOCK",
    PRINTSCREEN = "PRINT_SCREEN",
    PRTSC = "PRINT_SCREEN",
    LEFT = "LEFT_ARROW",
    RIGHT = "RIGHT_ARROW",
    UP = "UP_ARROW",
    DOWN = "DOWN_ARROW",
    ["0"] = "ZERO",
    ["1"] = "ONE",
    ["2"] = "TWO",
    ["3"] = "THREE",
    ["4"] = "FOUR",
    ["5"] = "FIVE",
    ["6"] = "SIX",
    ["7"] = "SEVEN",
    ["8"] = "EIGHT",
    ["9"] = "NINE",
    NUM0 = "NUM_ZERO",
    NUM1 = "NUM_ONE",
    NUM2 = "NUM_TWO",
    NUM3 = "NUM_THREE",
    NUM4 = "NUM_FOUR",
    NUM5 = "NUM_FIVE",
    NUM6 = "NUM_SIX",
    NUM7 = "NUM_SEVEN",
    NUM8 = "NUM_EIGHT",
    NUM9 = "NUM_NINE",
    NUMPAD0 = "NUM_ZERO",
    NUMPAD1 = "NUM_ONE",
    NUMPAD2 = "NUM_TWO",
    NUMPAD3 = "NUM_THREE",
    NUMPAD4 = "NUM_FOUR",
    NUMPAD5 = "NUM_FIVE",
    NUMPAD6 = "NUM_SIX",
    NUMPAD7 = "NUM_SEVEN",
    NUMPAD8 = "NUM_EIGHT",
    NUMPAD9 = "NUM_NINE",
    NUMPAD_0 = "NUM_ZERO",
    NUMPAD_1 = "NUM_ONE",
    NUMPAD_2 = "NUM_TWO",
    NUMPAD_3 = "NUM_THREE",
    NUMPAD_4 = "NUM_FOUR",
    NUMPAD_5 = "NUM_FIVE",
    NUMPAD_6 = "NUM_SIX",
    NUMPAD_7 = "NUM_SEVEN",
    NUMPAD_8 = "NUM_EIGHT",
    NUMPAD_9 = "NUM_NINE",
    MINUS = "OEM_MINUS",
    PLUS = "OEM_PLUS",
    COMMA = "OEM_COMMA",
    PERIOD = "OEM_PERIOD",
}

local KEY_DISPLAY_NAMES = {
    INS = "Insert",
    DEL = "Delete",
    HOME = "Home",
    END = "End",
    PAGE_UP = "PageUp",
    PAGE_DOWN = "PageDown",
    RETURN = "Enter",
    ESCAPE = "Esc",
    BACKSPACE = "Backspace",
    CAPS_LOCK = "CapsLock",
    NUM_LOCK = "NumLock",
    SCROLL_LOCK = "ScrollLock",
    PRINT_SCREEN = "PrintScreen",
    LEFT_ARROW = "Left",
    RIGHT_ARROW = "Right",
    UP_ARROW = "Up",
    DOWN_ARROW = "Down",
    ZERO = "0",
    ONE = "1",
    TWO = "2",
    THREE = "3",
    FOUR = "4",
    FIVE = "5",
    SIX = "6",
    SEVEN = "7",
    EIGHT = "8",
    NINE = "9",
    NUM_ZERO = "Num0",
    NUM_ONE = "Num1",
    NUM_TWO = "Num2",
    NUM_THREE = "Num3",
    NUM_FOUR = "Num4",
    NUM_FIVE = "Num5",
    NUM_SIX = "Num6",
    NUM_SEVEN = "Num7",
    NUM_EIGHT = "Num8",
    NUM_NINE = "Num9",
    OEM_MINUS = "-",
    OEM_PLUS = "+",
    OEM_COMMA = ",",
    OEM_PERIOD = ".",
}

local function TrimString(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function FormatKeyDisplay(canonical)
    if not canonical or canonical == "" then
        return "Disabled"
    end
    return KEY_DISPLAY_NAMES[canonical] or canonical
end

local function NormalizeBoolConfig(fieldName, rawVal, defaultVal, warnings)
    if rawVal == nil then
        return defaultVal
    end
    if type(rawVal) == "boolean" then
        return rawVal
    end
    if type(rawVal) == "string" then
        local s = TrimString(rawVal):lower()
        if s == "true" or s == "1" or s == "yes" or s == "on" then
            return true
        elseif s == "false" or s == "0" or s == "no" or s == "off" then
            return false
        end
    end
    table.insert(warnings, string.format("Invalid %s '%s', fallback to %s", fieldName, tostring(rawVal), tostring(defaultVal)))
    return defaultVal
end

local function NormalizeLanguageConfig(rawVal, warnings)
    if rawVal == nil then
        return DEFAULT_CONFIG.language
    end
    if type(rawVal) ~= "string" then
        table.insert(warnings, string.format("Invalid language type (%s), fallback to '%s'", type(rawVal), DEFAULT_CONFIG.language))
        return DEFAULT_CONFIG.language
    end
    local s = TrimString(rawVal):lower():gsub("_", "-")
    if s == "" or s == "auto" then
        return "auto"
    elseif s == "zh" or s:sub(1, 3) == "zh-" or s == "chinese" or s == "cn" then
        return "zh"
    elseif s == "en" or s:sub(1, 3) == "en-" or s == "english" then
        return "en"
    end
    table.insert(warnings, string.format("Unknown language '%s', fallback to '%s'", tostring(rawVal), DEFAULT_CONFIG.language))
    return DEFAULT_CONFIG.language
end

local function LookupUE4SSKey(canonical)
    local ok, code = pcall(function()
        if Key ~= nil then
            return Key[canonical]
        end
        return nil
    end)
    if ok and code ~= nil then
        return code
    end
    return nil
end

local function ResolveKeyConfig(fieldName, rawVal, defaultKeyName, allowDisable, warnings)
    local fallbackCode = LookupUE4SSKey(defaultKeyName)
    if rawVal == nil then
        return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
    end
    if allowDisable and rawVal == false then
        return "", "Disabled", nil
    end
    if type(rawVal) ~= "string" then
        table.insert(warnings, string.format("%s must be a string, fallback to '%s'", fieldName, defaultKeyName))
        return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
    end

    local cleaned = TrimString(rawVal):upper():gsub("[%s%-]+", "_")
    if cleaned == "" then
        if allowDisable then
            return "", "Disabled", nil
        end
        table.insert(warnings, string.format("%s cannot be empty, fallback to '%s'", fieldName, defaultKeyName))
        return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
    end

    local canonical = KEY_ALIASES[cleaned] or cleaned
    local code = LookupUE4SSKey(canonical)
    if code ~= nil then
        return canonical, FormatKeyDisplay(canonical), code
    end

    -- 兼容类似 PAGE_UP 去下划线或直接匹配别名
    local compact = cleaned:gsub("_", "")
    local aliasFromCompact = KEY_ALIASES[compact]
    if aliasFromCompact then
        local aliasCode = LookupUE4SSKey(aliasFromCompact)
        if aliasCode ~= nil then
            return aliasFromCompact, FormatKeyDisplay(aliasFromCompact), aliasCode
        end
    end

    table.insert(warnings, string.format("Invalid %s '%s', fallback to '%s'", fieldName, tostring(rawVal), defaultKeyName))
    return defaultKeyName, FormatKeyDisplay(defaultKeyName), fallbackCode
end

local function LoadUserConfig()
    local warnings = {}
    local rawCfg = {}

    local okOpen, f = pcall(io.open, CONFIG_PATH, "rb")
    if okOpen and f then
        local okRead, content = pcall(function() return f:read("*a") end)
        f:close()
        if okRead and type(content) == "string" then
            -- 手动剥离 UTF-8 BOM (EF BB BF)，兼容 Windows 记事本保存
            if content:sub(1, 3) == "\239\187\191" then
                content = content:sub(4)
            end
            local env = {}
            local chunk, loadErr = load(content, "@config.lua", "t", env)
            if not chunk then
                table.insert(warnings, "config.lua syntax error, using defaults: " .. tostring(loadErr))
            else
                local okRun, res = pcall(chunk)
                if not okRun then
                    table.insert(warnings, "config.lua runtime error, using defaults: " .. tostring(res))
                elseif type(res) == "table" then
                    rawCfg = res
                else
                    -- 兼容直接赋值写法（例如 language = "en"）
                    rawCfg = env
                end
            end
        else
            table.insert(warnings, "Failed to read config.lua, using defaults")
        end
    else
        table.insert(warnings, "config.lua not found, using defaults")
    end

    local lang = NormalizeLanguageConfig(rawCfg.language, warnings)
    local toggleName, toggleDisplay, toggleCode = ResolveKeyConfig("toggleKey", rawCfg.toggleKey, DEFAULT_CONFIG.toggleKey, false, warnings)
    local lockName, lockDisplay, lockCode = ResolveKeyConfig("lockRadiusKey", rawCfg.lockRadiusKey, DEFAULT_CONFIG.lockRadiusKey, false, warnings)
    local consumeSoil = NormalizeBoolConfig("consumeSoil", rawCfg.consumeSoil, DEFAULT_CONFIG.consumeSoil, warnings)
    local soilKeyName, soilKeyDisplay, soilKeyCode = ResolveKeyConfig("soilToggleKey", rawCfg.soilToggleKey, DEFAULT_CONFIG.soilToggleKey, true, warnings)

    -- 重复绑定检测（仅警告，不崩溃）
    local seen = {}
    for _, item in ipairs({
        { label = "toggleKey", name = toggleName },
        { label = "lockRadiusKey", name = lockName },
        { label = "soilToggleKey", name = soilKeyName },
    }) do
        if item.name ~= "" then
            if seen[item.name] then
                table.insert(warnings, string.format("Duplicate key '%s' bound to %s and %s", item.name, seen[item.name], item.label))
            else
                seen[item.name] = item.label
            end
        end
    end

    Config.language = lang
    Config.toggleKeyName = toggleName
    Config.toggleKeyDisplay = toggleDisplay
    Config.toggleKeyCode = toggleCode
    Config.lockRadiusKeyName = lockName
    Config.lockRadiusKeyDisplay = lockDisplay
    Config.lockRadiusKeyCode = lockCode
    Config.consumeSoil = consumeSoil
    Config.soilToggleKeyName = soilKeyName
    Config.soilToggleKeyDisplay = soilKeyDisplay
    Config.soilToggleKeyCode = soilKeyCode
    Config.warnings = warnings

    State.consumeSoil = consumeSoil
end

-- ============================================================
-- 通用安全工具
-- ============================================================
local function IsValidUObject(obj)
    if obj == nil then return false end
    local ok, valid = pcall(function()
        return obj:IsValid()
    end)
    return ok and valid == true
end

local function SafeGetFullName(obj)
    if not IsValidUObject(obj) then return "<invalid>" end
    local ok, name = pcall(function() return obj:GetFullName() end)
    if ok and name then return tostring(name) end
    return "<unknown>"
end

local function SafeReadVec(vec)
    if vec == nil then return nil end
    local ok, x, y, z = pcall(function()
        return vec.X, vec.Y, vec.Z
    end)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return { X = x, Y = y, Z = z }
    end
    return nil
end

local function FormatVec(v)
    if not v then return "nil" end
    return string.format("(%.2f, %.2f, %.2f)", v.X, v.Y, v.Z)
end

local function VecSub(a, b)
    return { X = a.X - b.X, Y = a.Y - b.Y, Z = a.Z - b.Z }
end

local function VecAdd(a, b)
    return { X = a.X + b.X, Y = a.Y + b.Y, Z = a.Z + b.Z }
end

local function VecScale(a, s)
    return { X = a.X * s, Y = a.Y * s, Z = a.Z * s }
end

local function VecLen(a)
    return math.sqrt(a.X * a.X + a.Y * a.Y + a.Z * a.Z)
end

local function VecDist(a, b)
    return VecLen(VecSub(a, b))
end

-- 安全写入 UE FVector 字段（优先原地修改 X/Y/Z，必要时通过表写回父对象）
local function SafeWriteVecField(container, fieldName, targetVec)
    local okInPlace = pcall(function()
        local f = container[fieldName]
        f.X = targetVec.X
        f.Y = targetVec.Y
        f.Z = targetVec.Z
    end)

    -- 回读校验，确保确实写进了底层结构体内存（而非临时拷贝）
    if okInPlace then
        local check = nil
        pcall(function() check = SafeReadVec(container[fieldName]) end)
        if check and VecDist(check, targetVec) < 0.05 then
            return true, "inplace"
        end
    end

    -- 备用方案：整表赋值写回
    local okAssign = pcall(function()
        container[fieldName] = { X = targetVec.X, Y = targetVec.Y, Z = targetVec.Z }
    end)
    if okAssign then
        local check = nil
        pcall(function() check = SafeReadVec(container[fieldName]) end)
        if check and VecDist(check, targetVec) < 0.05 then
            return true, "assign"
        end
    end

    return false, "failed"
end

local function SafeToNumber(val)
    if type(val) == "number" then return val end
    local ok, n = pcall(function() return tonumber(val) end)
    if ok and type(n) == "number" then return n end
    local okGet, inner = pcall(function() return val:get() end)
    if okGet and type(inner) == "number" then return inner end
    return nil
end

-- 兼容 UE4SS RemoteUnrealParam 解包
local function UnwrapParam(p)
    if p == nil then return nil end
    local ok, val = pcall(function() return p:get() end)
    if ok and val ~= nil then
        return val
    end
    return p
end

-- 仅判断当前客户端本地玩家控制器，防止联机误改队友地形操作
local function IsLocalController(pc)
    if not IsValidUObject(pc) then return false end
    local ok, isLocal = pcall(function()
        if pc.IsLocalPlayerController then
            return pc:IsLocalPlayerController()
        end
        return false
    end)
    if ok then
        return isLocal == true
    end
    -- 若缺少 IsLocalPlayerController 反射，保守比对顶部缓存的 UEHelpers
    if UEHelpers and UEHelpers.GetPlayerController then
        local okPc, localPc = pcall(UEHelpers.GetPlayerController)
        if okPc and IsValidUObject(localPc) then
            return SafeGetFullName(pc) == SafeGetFullName(localPc)
        end
    end
    return false
end

-- ============================================================
-- 获取本地玩家、地形工具与当前星球球心
-- ============================================================
local function GetLocalPlayerController()
    if IsValidUObject(State.cachedPC) and IsLocalController(State.cachedPC) then
        return State.cachedPC
    end
    State.cachedPC = nil

    if UEHelpers and UEHelpers.GetPlayerController then
        local ok, pc = pcall(UEHelpers.GetPlayerController)
        if ok and IsValidUObject(pc) then
            State.cachedPC = pc
            return pc
        end
    end
    local okFind, controllers = pcall(FindAllOf, "AstroPlayerController")
    if okFind and controllers then
        for _, pc in ipairs(controllers) do
            if IsLocalController(pc) then
                State.cachedPC = pc
                return pc
            end
        end
    end
    return nil
end

local function GetLocalPawn(pc)
    pc = pc or GetLocalPlayerController()
    if IsValidUObject(pc) then
        local ok, pawn = pcall(function() return pc.Pawn end)
        if ok and IsValidUObject(pawn) then
            return pawn
        end
        local okAck, ackPawn = pcall(function() return pc.AcknowledgedPawn end)
        if okAck and IsValidUObject(ackPawn) then
            return ackPawn
        end
    end
    return nil
end

local function GetLocalDeformTool(pc)
    local pawn = GetLocalPawn(pc)
    if IsValidUObject(pawn) then
        local okTool, tool = pcall(function()
            if pawn.GetDeformTool then
                return pawn:GetDeformTool()
            end
            return pawn.CachedDeformTool
        end)
        if okTool and IsValidUObject(tool) then
            return tool
        end
    end
    -- 兜底扫描时必须校验归属当前本地玩家，绝不误拿联机队友的 DeformTool
    local pcName = IsValidUObject(pc) and SafeGetFullName(pc) or nil
    local pawnName = IsValidUObject(pawn) and SafeGetFullName(pawn) or nil
    local okFind, tools = pcall(FindAllOf, "DeformTool")
    if okFind and tools then
        for _, t in ipairs(tools) do
            if IsValidUObject(t) then
                local name = SafeGetFullName(t)
                if not name:find("Default__") then
                    local matched = false
                    pcall(function()
                        if pcName and IsValidUObject(t.OwningController) and SafeGetFullName(t.OwningController) == pcName then
                            matched = true
                        elseif pawnName and IsValidUObject(t.OwningCharacter) and SafeGetFullName(t.OwningCharacter) == pawnName then
                            matched = true
                        end
                    end)
                    if matched then
                        return t
                    end
                end
            end
        end
    end
