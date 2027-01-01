    return nil
end

local function GetActorLocationVec(actor)
    if not IsValidUObject(actor) then return nil end
    local ok, loc = pcall(function() return actor:K2_GetActorLocation() end)
    if ok and loc then
        return SafeReadVec(loc)
    end
    return nil
end

-- 安全读取星球球心坐标（优先 ASolarBody:GetCenter()，回退 K2_GetActorLocation()）
local function GetSolarBodyCenterVec(body)
    if not IsValidUObject(body) then return nil end
    local okC, c = pcall(function()
        if body.GetCenter then
            return SafeReadVec(body:GetCenter())
        end
        return nil
    end)
    if okC and c then
        return c
    end
    return GetActorLocationVec(body)
end

-- 处理跨星球 / 切场景后的状态自动安全重置
local function HandlePlanetChange(newPlanetName, newCenter)
    if newPlanetName == nil then return end
    if State.lastPlanetName ~= nil and State.lastPlanetName ~= newPlanetName then
        Log(string.format("检测到切换星球: %s -> %s，已重置临时笔划状态",
            tostring(State.lastPlanetName), tostring(newPlanetName)),
            "Planet changed -> reset stroke state")
        State.strokeRadius = nil
        State.lastAimLocation = nil
        State.lastClientSubmitClock = 0
        State.lastActiveDeformClock = 0
        State.brushMaterialStale = true
        if State.radiusLocked then
            State.radiusLocked = false
            State.lockedRadius = nil
            Log("跨星球安全保护: 已自动解除旧星球基准海拔锁定",
                "Planet changed -> auto unlocked altitude")
            if ShowLocalizedToast then
                ShowLocalizedToast("planet_unlock", ASTRO_COLOR.GoldenYellow, ASTRO_SOUND.Unlock)
            end
        end
    end
    State.lastPlanetCenter = newCenter
    State.lastPlanetName = newPlanetName
end

-- 获取当前所在星球球心 C（厘米）
local function GetPlanetCenter(refPos, pc)
    -- 优先级 1：从本地角色 LocalSolarBody 读取（每次实时校验 IsValid，不长期缓存 UObject 指针）
    local pawn = GetLocalPawn(pc)
    if IsValidUObject(pawn) then
        local okBody, body = pcall(function()
            local b = pawn.LocalSolarBody
            if not IsValidUObject(b) and pawn.GetLocalSolarBody then
                b = pawn:GetLocalSolarBody()
            end
            return b
        end)
        if okBody and IsValidUObject(body) then
            local c = GetSolarBodyCenterVec(body)
            if c then
                local bName = SafeGetFullName(body)
                HandlePlanetChange(bName, c)
                return c, bName
            end
        end
    end

    -- 优先级 2：遍历 AstroPlanet / SolarBody 挑选距离参考点最近的球体（加 0.5s 冷却限频避免每帧全表扫描）
    local now = os.clock()
    if (now - State.lastPlanetScanClock) < 0.5 then
        return State.lastPlanetCenter, State.lastPlanetName
    end
    State.lastPlanetScanClock = now

    local bestCenter, bestDist, bestName = nil, math.huge, nil
    for _, clsName in ipairs({ "AstroPlanet", "SolarBody" }) do
        local okList, list = pcall(FindAllOf, clsName)
        if okList and list then
            for _, body in ipairs(list) do
                if IsValidUObject(body) then
                    local fullName = SafeGetFullName(body)
                    if not fullName:find("Default__") then
                        local c = GetSolarBodyCenterVec(body)
                        if c then
                            if refPos then
                                local d = VecDist(refPos, c)
                                if d < bestDist then
                                    bestDist = d
                                    bestCenter = c
                                    bestName = fullName
                                end
                            else
                                bestCenter = c
                                bestName = fullName
                                break
                            end
                        end
                    end
                end
            end
        end
        if bestCenter then break end
    end

    if bestCenter then
        HandlePlanetChange(bestName, bestCenter)
        return bestCenter, bestName
    end

    return State.lastPlanetCenter, State.lastPlanetName
end

-- 采样用于 Home 锁高的当前目标位置（优先 toolHit 实时缓存，其次 tool.HitLocation，再其次 GetDeformLocation，最后回退玩家位置）
local function SampleAimLocation(pc)
    local now = os.clock()
    -- 1. 若最近 1.5 秒内 HandleTerrainTool Hook 捕获过 toolHit 瞄准点，优先使用
    if State.lastAimLocation and (now - State.lastAimClock) < 1.5 then
        return State.lastAimLocation, "hook_cache"
    end

    -- 2. 直接查询本地 DeformTool 的真实属性 HitLocation / 方法 GetDeformLocation
    local tool = GetLocalDeformTool(pc)
    if IsValidUObject(tool) then
        local okHit, hv = pcall(function() return SafeReadVec(tool.HitLocation) end)
        if okHit and hv and VecLen(hv) > 1.0 then
            return hv, "DeformTool.HitLocation"
        end
        local okFn, fv = pcall(function() return SafeReadVec(tool:GetDeformLocation()) end)
        if okFn and fv and VecLen(fv) > 1.0 then
            return fv, "DeformTool:GetDeformLocation"
        end
    end

    -- 3. 回退使用本地角色坐标
    local pawn = GetLocalPawn(pc)
    local pLoc = GetActorLocationVec(pawn)
    if pLoc then
        return pLoc, "Pawn:K2_GetActorLocation"
    end

    return nil, "none"
end

-- ============================================================
-- Hook 注册辅助
-- ============================================================
local function TryRegisterHook(key, funcPath, callback)
    if State.hooksRegistered[key] then
        return true
    end
    local ok, err = pcall(function()
        RegisterHook(funcPath, callback)
    end)
    if ok then
        State.hooksRegistered[key] = true
        Log("Hook 注册成功: " .. funcPath, "Hook OK: " .. funcPath)
        return true
    else
        Log("Hook 注册失败 (稍后可重试): " .. funcPath .. " | " .. tostring(err),
            "Hook FAIL: " .. funcPath)
        return false
    end
end

-- ============================================================
-- 主动构造 FDeformationParamsT2 并调用 AstroGameState:DoDeformation
-- ============================================================
local function InspectDeformationParamsStruct(force)
    if State.deformStructInspected and not force then
        return State.deformStructFields, State.deformStructFieldCount
    end
    State.deformStructInspected = true
    local fields = {}
    local list = {}

    local function CollectFromStruct(structObj, label)
        if not IsValidUObject(structObj) then return false end
        local okEach = pcall(function()
            structObj:ForEachProperty(function(prop)
                local pName = prop:GetFName():ToString()
                local pType = prop:GetClass():GetFName():ToString()
                if not fields[pName] then
                    fields[pName] = pType
                    table.insert(list, pName .. ":" .. pType)
                end
                if pName == "Instigator" and State.instigatorTargetClass == nil then
                    pcall(function()
                        if prop.GetPropertyClass then
                            local pcObj = prop:GetPropertyClass()
                            if IsValidUObject(pcObj) then
                                local cName = nil
                                pcall(function() cName = pcObj:GetFName():ToString() end)
                                if not cName or cName == "" then
                                    cName = SafeGetFullName(pcObj)
                                end
                                if cName and cName ~= "" and cName ~= "<invalid>" then
                                    State.instigatorTargetClass = cName
                                    Log("DeformationParamsT2.Instigator 目标类型: " .. tostring(cName),
                                        "Instigator class: " .. tostring(cName))
                                end
                            end
                        end
                    end)
                end
            end)
        end)
        if okEach and #list > 0 then
            Log(string.format("已解析 DeformationParamsT2 结构 (%s, %d 字段): %s",
                label, #list, table.concat(list, ", ")),
                string.format("Inspected DeformationParamsT2 (%d fields)", #list))
            return true
        end
        return false
    end

    -- 优先级 1：直接查找 /Script/Terrain2.DeformationParamsT2
    local okFind, st = pcall(StaticFindObject, "/Script/Terrain2.DeformationParamsT2")
    if okFind and CollectFromStruct(st, "/Script/Terrain2.DeformationParamsT2") then
        State.deformStructFields = fields
        State.deformStructFieldCount = #list
        return fields, #list
    end

    -- 优先级 2：从 /Script/Astro.AstroGameState:DoDeformation 第一个 StructProperty 参数反查 GetStruct()
    local okFn, fn = pcall(StaticFindObject, "/Script/Astro.AstroGameState:DoDeformation")
    if okFn and IsValidUObject(fn) then
        pcall(function()
            fn:ForEachProperty(function(prop)
                local pt = prop:GetClass():GetFName():ToString()
                if pt == "StructProperty" and prop.GetStruct then
                    local innerSt = prop:GetStruct()
                    CollectFromStruct(innerSt, "DoDeformation.params->GetStruct()")
                end
            end)
        end)
    end

    State.deformStructFields = fields
    State.deformStructFieldCount = #list
    if #list == 0 then
        Log("警告: 未能通过反射枚举 DeformationParamsT2 字段，将使用安全默认字段集",
            "WARN: DeformationParamsT2 fields unavailable; using defaults")
    end
    return fields, #list
end

-- 观测到有效 GameState 时对比名称/失效标记，替代全局 NotifyOnNewObject 检测切换存档
local function NotifyGameStateObserved(gs)
    local gsName = SafeGetFullName(gs)
    if gsName == "<invalid>" or gsName == "<unknown>" then return end
    local changed = State.gameStateWasInvalidated or (State.lastGameStateName ~= nil and State.lastGameStateName ~= gsName)
    State.gameStateWasInvalidated = false
    State.lastGameStateName = gsName
    if changed then
        State.radiusLocked = false
        State.lockedRadius = nil
        State.strokeRadius = nil
        State.lastPlanetCenter = nil
        State.lastPlanetName = nil
        State.lastAimLocation = nil
        State.lastClientSubmitClock = 0
        State.lastActiveDeformClock = 0
        State.inSelfDeformCall = false
        State.brushMaterialStale = true
        State.cachedPC = nil
        Log("检测到新 GameState，已重置星球缓存与海拔锁定状态",
            "New GameState -> reset planet & altitude lock")
    end
end

-- O(1) 缓存直读优先，仅在缓存缺失或失效时回退 World.GameState 与 FindAllOf
local function GetAstroGameState(pc)
    if State.cachedGameState ~= nil then
        if IsValidUObject(State.cachedGameState) then
            return State.cachedGameState
        end
        State.gameStateWasInvalidated = true
        State.cachedGameState = nil
    end

    local found = nil

    -- 优先级 1：从传入控制器（或缓存控制器）的 GetWorld().GameState 读取（O(1)）
    local refPc = IsValidUObject(pc) and pc or (IsValidUObject(State.cachedPC) and State.cachedPC or nil)
    if refPc then
        local okW, w = pcall(function() return refPc:GetWorld() end)
        if okW and IsValidUObject(w) then
            local okGS, gs = pcall(function() return w.GameState end)
            if okGS and IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                found = gs
            end
        end
    end

    -- 优先级 2：从顶部缓存的 UEHelpers.GetWorld().GameState 读取（O(1)）
    if not found and UEHelpers and UEHelpers.GetWorld then
        local okW, w = pcall(UEHelpers.GetWorld)
        if okW and IsValidUObject(w) then
            local okGS, gs = pcall(function() return w.GameState end)
            if okGS and IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                found = gs
            end
        end
    end

    -- 优先级 3（最后兜底）：全表查找非默认实例
    if not found then
        local okList, list = pcall(FindAllOf, "AstroGameState")
        if okList and list then
            for _, gs in ipairs(list) do
                if IsValidUObject(gs) and not SafeGetFullName(gs):find("Default__") then
                    found = gs
                    break
                end
            end
        end
    end

    if found then
        State.cachedGameState = found
        NotifyGameStateObserved(found)
        return found
    end
    return nil
end

-- 根据泥土消耗开关与反射类型解析 DeformationParamsT2.Instigator
local function ResolveDeformInstigator(tool, pawn, useToolInstigator)
    if not useToolInstigator then
        if IsValidUObject(pawn) then
            return pawn, "pawn"
        end
        return nil, "none"
    end

    if type(State.instigatorTargetClass) == "string" and State.instigatorTargetClass:find("DeformEventReceiver") then
        local okRecv, recv = pcall(function() return tool.EventReceiver end)
        if okRecv and IsValidUObject(recv) then
            return recv, "receiver"
        end
    end

    if IsValidUObject(tool) then
        return tool, "tool"
    end
    if IsValidUObject(pawn) then
        return pawn, "pawn_fallback"
    end
    return nil, "none"
end

-- 安全检测当前存档是否处于创造模式
local function IsCreativeModeActiveSafe(gs)
    if not IsValidUObject(gs) then
        return false
    end
    local okFn, valFn = pcall(function()
        if gs.IsCreativeModeActive then
            return gs:IsCreativeModeActive()
        end
        return nil
    end)
    if okFn and type(valFn) == "boolean" then
        return valFn
    end
    local okProp, valProp = pcall(function()
        return gs.bCreativeModeActive
    end)
    if okProp and type(valProp) == "boolean" then
        return valProp
    end
    return false
end

-- 创造模式下同步游戏原版「变形时不收集资源」设置
local function IsCreativeNoResourceCollection(controller)
    if not IsValidUObject(controller) then
        return false
    end
    local okFn, val = pcall(function()
        if controller.IsCreativeCollectResourcesWhileDeformingDisabled then
            return controller:IsCreativeCollectResourcesWhileDeformingDisabled()
        end
        return false
    end)
    return okFn and val == true
end

-- 生存模式下刷新土壤罐缓存并判断是否有足够土壤用于填洼整平
local function HasSoilForAdditiveFlatten(tool)
    if not IsValidUObject(tool) then
        return false, nil
    end

    -- 拦截 HandleTerrainTool 后原版可能未自动刷新储备状态，先主动刷新一次
    pcall(function()
        if tool.DetermineSedimentTankAmount then
            tool:DetermineSedimentTankAmount()
        end
    end)

    local sedAvail = nil
    pcall(function()
        if tool.GetSedimentAvailable then
            sedAvail = SafeToNumber(tool:GetSedimentAvailable())
        end
    end)
    if sedAvail == nil then
        pcall(function()
            sedAvail = SafeToNumber(tool.TotalSedimentAvailable)
        end)
    end

    local okRes, hasRes = pcall(function()
        if tool.HasTankReservesNecessaryToAdditivelyDeform then
            return tool:HasTankReservesNecessaryToAdditivelyDeform()
        end
        return nil
    end)
    if okRes and type(hasRes) == "boolean" then
        return hasRes, sedAvail
    end

    if type(sedAvail) == "number" then
        return (sedAvail > 0.0001), sedAvail
    end
    -- 反射意外缺失时保守放行，避免整平完全失效
    return true, nil
end

local function BuildDeformParamsTable(fieldsMap, fieldCount, tool, pawn, newPos, newNormal, effectiveOp, dt, useToolInstigator, noResourceCollection)
    local useAllDefaults = (fieldCount == 0)
    local function Has(name)
        return useAllDefaults or (fieldsMap[name] ~= nil)
    end

    local scale = 350.0
    pcall(function()
        if tool.GetEffectiveBrushScale then
            local s = tool:GetEffectiveBrushScale()
            if type(s) == "number" and s > 10.0 then scale = s end
        elseif type(tool.BaseBrushDeformationScale) == "number" and tool.BaseBrushDeformationScale > 10.0 then
            scale = tool.BaseBrushDeformationScale
        end
    end)

    local intensity = 0.5
    pcall(function()
        if tool.GetEffectiveDeformationIntensity then
            local it = tool:GetEffectiveDeformationIntensity()
            if type(it) == "number" and it > 0.0 then intensity = it end
        elseif type(tool.BaseDeformationItensity) == "number" and tool.BaseDeformationItensity > 0.0 then
            intensity = tool.BaseDeformationItensity
        end
    end)

    local hardness = 0
    pcall(function()
        if tool.AuthorityGetEffectiveHardnessTier then
            local h = tool:AuthorityGetEffectiveHardnessTier()
            if type(h) == "number" then hardness = math.floor(h) end
        end
    end)

    -- 实测原版默认中性灰土材质索引为 128（HardnessLevel=0）；FlattenSubtractOnly(7)（含空罐降级）对齐原版传 -1；
    -- 其余填土整平优先复用地形枪当前有效材质索引（兼容地形分析仪/选色），跨星球/切档残留期与无效值回退 128
    local materialIndex = 128
    if effectiveOp == 7 then
        materialIndex = -1
    else
        pcall(function()
            local m = SafeToNumber(tool.BrushMaterialIndex)
            if State.brushMaterialStale then
                if m == nil or m < 0 or m > 32767 or math.floor(m) == 128 then
                    State.brushMaterialStale = false
                end
            elseif m ~= nil and m >= 0 and m <= 32767 then
                materialIndex = math.floor(m)
            end
        end)
    end

    local instObj, instTag = ResolveDeformInstigator(tool, pawn, useToolInstigator)

    State.deformSeq = State.deformSeq + 1
    local t = {}

    if Has("Instigator") and IsValidUObject(instObj) then t.Instigator = instObj end
    if Has("Location") then t.Location = { X = newPos.X, Y = newPos.Y, Z = newPos.Z } end
    if Has("Center") then t.Center = { X = newPos.X, Y = newPos.Y, Z = newPos.Z } end
    if Has("Normal") then t.Normal = { X = newNormal.X, Y = newNormal.Y, Z = newNormal.Z } end
    if Has("DeformationNormal") then t.DeformationNormal = { X = newNormal.X, Y = newNormal.Y, Z = newNormal.Z } end
    if Has("Operation") then t.Operation = effectiveOp end
    if Has("Shape") then t.Shape = 0 end
    if Has("Scale") then t.Scale = scale end
    if Has("Intensity") then t.Intensity = intensity end
    if Has("DeltaTime") then t.DeltaTime = dt end
    if Has("HardnessPenetration") then t.HardnessPenetration = hardness end
    if Has("SequenceNumber") then t.SequenceNumber = (State.deformSeq % 65535) + 1 end
    if Has("MaterialIndex") then t.MaterialIndex = materialIndex end
    if Has("ForceRemoveDecorators") then t.ForceRemoveDecorators = false end
    if Has("CreativeModeNoResourceCollection") then t.CreativeModeNoResourceCollection = (noResourceCollection == true) end
    if Has("bUseAlternatePolygonization") then t.bUseAlternatePolygonization = false end
    if Has("bEasyUnbury") then t.bEasyUnbury = false end
    if Has("bForceUnburyWithNoDeformationEvent") then t.bForceUnburyWithNoDeformationEvent = false end
    if Has("AutoCreateResourceEfficiency") then t.AutoCreateResourceEfficiency = 0.0 end

    return t, scale, intensity, hardness, instTag
end

-- ============================================================
-- v0.7.0 游戏内官方原生 Toast 通知与 UI 音效
-- 说明：优先调用 AstroNotificationStatics:PresentBiomeToastNotification（单槽即时顶替、
--       不排队、无冷却、与游戏普通 Toast 隔离），极端情况下回退 PresentToastNotification。
--       仅纯本地调用（不走网络 RPC），单机/房主/客机均可直接显示。
-- ============================================================
local function MakeFText(str)
    local textStr = tostring(str or "")
    -- 1. 优先尝试 UE4SS 全局 FText(string) 构造器
    if type(FText) == "function" then
        local okFt, ft = pcall(FText, textStr)
        if okFt and ft ~= nil then
            return ft, "global_FText"
        end
    end
    -- 2. 回退尝试 KismetTextLibrary:Conv_StringToText(string)
    local okK, ftK = pcall(function()
        local lib = StaticFindObject("/Script/Engine.Default__KismetTextLibrary")
        if IsValidUObject(lib) and lib.Conv_StringToText then
            return lib:Conv_StringToText(textStr)
        end
        return nil
    end)
    if okK and ftK ~= nil then
        return ftK, "KismetTextLibrary"
    end
    -- 绝不传裸 string 冒险
    return nil, "unavailable"
end

local function IsBadToastIconName(name)
    if not name then return true end
    local lower = name:lower()
    return lower:find("oxygen") ~= nil
        or lower:find("suffocat") ~= nil
        or lower:find("nopower") ~= nil
        or lower:find("no_power") ~= nil
end

local function ProbeNotificationDatabase(statics)
    if State.toastDbProbed then return end
    State.toastDbProbed = true

    pcall(function()
        if not (IsValidUObject(statics) and statics.GetAstroNotificationDatabase) then
            return
        end
        local db = statics:GetAstroNotificationDatabase()
        if not IsValidUObject(db) then
            Log("Toast 数据库探查: GetAstroNotificationDatabase 返回无效对象",
                "ToastDB probe: invalid db object")
            return
        end

        -- 优先借用清爽的通用任务图标 MissionObjectiveProgressNotifIcon
        pcall(function()
            local icon = db.MissionObjectiveProgressNotifIcon
            if IsValidUObject(icon) then
                State.toastDefaultIcon = icon
            end
        end)

        -- 图标兜底：从名称含 Icon 且非缺氧/断电警告的 ObjectProperty 中挑选
        if State.toastDefaultIcon == nil then
            local cls = nil
            pcall(function() cls = db:GetClass() end)
            if IsValidUObject(cls) then
                pcall(function()
                    cls:ForEachProperty(function(prop)
                        if State.toastDefaultIcon ~= nil then return end
                        local pName, pType = nil, nil
                        pcall(function() pName = prop:GetFName():ToString() end)
                        pcall(function() pType = prop:GetClass():GetFName():ToString() end)
                        if pType == "ObjectProperty" and pName and pName:lower():find("icon") and not IsBadToastIconName(pName) then
                            pcall(function()
                                local obj = db[pName]
                                if IsValidUObject(obj) and not IsBadToastIconName(SafeGetFullName(obj)) then
                                    State.toastDefaultIcon = obj
                                end
                            end)
                        end
                    end)
                end)
            end
        end
    end)

    local iconName = IsValidUObject(State.toastDefaultIcon) and SafeGetFullName(State.toastDefaultIcon) or "nil"
    Log("Toast 图标探查完成: icon=" .. iconName,
        "ToastDB probed: hasIcon=" .. tostring(IsValidUObject(State.toastDefaultIcon)))
end

local function GetToastStatics()
    local statics = State.toastStatics
    if not IsValidUObject(statics) then
        local okFind, found = pcall(StaticFindObject, "/Script/Astro.Default__AstroNotificationStatics")
        if okFind and IsValidUObject(found) then
            statics = found
            State.toastStatics = found
        else
            statics = nil
        end
    end
    if not IsValidUObject(statics) or (not statics.PresentBiomeToastNotification and not statics.PresentToastNotification) then
        return nil
    end
    return statics
end

ShowNativeToast = function(title, body, badgeColor, soundEvent, pc)
    local targetPc = IsValidUObject(pc) and pc or GetLocalPlayerController()
    if not IsValidUObject(targetPc) then
        return false
    end

    local statics = GetToastStatics()
    if not statics then
        Log("Toast 发送跳过: 未找到 Default__AstroNotificationStatics 或通知函数",
            "Toast SKIP: AstroNotificationStatics unavailable")
        return false
    end

    ProbeNotificationDatabase(statics)

    local titleText, ftModeT = MakeFText(title)
    local bodyText, ftModeB = MakeFText(body)
    if titleText == nil or bodyText == nil then
        Log(string.format("Toast 发送跳过: FText 构造失败 (title=%s body=%s)", tostring(ftModeT), tostring(ftModeB)),
            "Toast SKIP: FText unavailable")
        return false
    end

    local color = badgeColor or ASTRO_COLOR.AstroBlue
    local snd = (soundEvent ~= nil) and tostring(soundEvent) or ""
    local hasIcon = IsValidUObject(State.toastDefaultIcon)
    local authoringData = {
        CustomBadgeColor = color,
        ToastTitle = titleText,
        ToastText = bodyText,
        SoundEvent = snd,
    }
    if hasIcon then
        authoringData.ResourceObjectBadge = State.toastDefaultIcon
    end

    -- 优先使用官方单槽即时顶替接口 PresentBiomeToastNotification（0ms 替换、不排队、与普通 Toast 隔离）
    local apiName = "Toast"
    local okCall, errCall = false, nil
    if statics.PresentBiomeToastNotification then
        apiName = "BiomeToast"
        okCall, errCall = pcall(function()
            statics:PresentBiomeToastNotification(targetPc, authoringData)
        end)
    else
        okCall, errCall = pcall(function()
            statics:PresentToastNotification(targetPc, authoringData, false)
        end)
    end

    if (not okCall) or State.toastLogCount < 10 then
        if okCall then
            State.toastLogCount = State.toastLogCount + 1
        end
        Log(string.format(
            "Toast 发送 [%s] api=%s ok=%s err=%s ft=%s/%s color=%s icon=%s snd=%s",
            tostring(title), apiName, tostring(okCall), tostring(errCall),
            tostring(ftModeT), tostring(ftModeB), tostring(color),
            tostring(hasIcon), tostring(snd)
        ), string.format(
            "Toast api=%s ok=%s ft=%s color=%s icon=%s",
            apiName, tostring(okCall), tostring(ftModeT), tostring(color), tostring(hasIcon)
        ))
    end

    return okCall
end

-- ============================================================
-- v0.8.0 自动游戏语言识别与双语 Toast 文案（仅在 GameThread 调用）
-- ============================================================
local function SafeUnrealStringToLua(val)
    if val == nil then return nil end
