    if type(val) == "string" then
        return val
    end
    local okToStr, s = pcall(function()
        if val.ToString then
            return val:ToString()
        end
        return nil
    end)
    if okToStr and type(s) == "string" then
        return s
    end
    local okT, ts = pcall(tostring, val)
    if okT and type(ts) == "string" and not ts:find("^userdata:") and not ts:find("^table:") then
        return ts
    end
    return nil
end

local function DetectGameLanguage()
    local detectedRaw = nil
    local source = "fallback"

    -- 优先级 1：KismetInternationalizationLibrary (GetCurrentLanguage -> GetCurrentCulture)
    local lib = State.i18nLib
    if not IsValidUObject(lib) then
        local okFind, found = pcall(StaticFindObject, "/Script/Engine.Default__KismetInternationalizationLibrary")
        if okFind and IsValidUObject(found) then
            lib = found
            State.i18nLib = found
        else
            lib = nil
        end
    end

    if IsValidUObject(lib) then
        local okLang, langVal = pcall(function()
            if lib.GetCurrentLanguage then
                return lib:GetCurrentLanguage()
            end
            return nil
        end)
        if okLang then
            local s = SafeUnrealStringToLua(langVal)
            if s and TrimString(s) ~= "" then
                detectedRaw = s
                source = "GetCurrentLanguage"
            end
        end

        if not detectedRaw then
            local okCul, culVal = pcall(function()
                if lib.GetCurrentCulture then
                    return lib:GetCurrentCulture()
                end
                return nil
            end)
            if okCul then
                local s = SafeUnrealStringToLua(culVal)
                if s and TrimString(s) ~= "" then
                    detectedRaw = s
                    source = "GetCurrentCulture"
                end
            end
        end
    end

    -- 优先级 2：兜底 KismetSystemLibrary:GetDefaultLanguage()
    if not detectedRaw then
        local okSys, sysVal = pcall(function()
            local sysLib = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            if IsValidUObject(sysLib) and sysLib.GetDefaultLanguage then
                return sysLib:GetDefaultLanguage()
            end
            return nil
        end)
        if okSys then
            local s = SafeUnrealStringToLua(sysVal)
            if s and TrimString(s) ~= "" then
                detectedRaw = s
                source = "KismetSystemLibrary.GetDefaultLanguage"
            end
        end
    end

    local resolved = "en"
    if detectedRaw then
        local lower = TrimString(detectedRaw):lower():gsub("_", "-")
        if lower:sub(1, 2) == "zh" or lower:find("chinese", 1, true) then
            resolved = "zh"
        end
    end

    if State.lastDetectedLang ~= resolved then
        State.lastDetectedLang = resolved
        Log(string.format("Auto language detected: %s (raw=%s, src=%s)",
            resolved, tostring(detectedRaw), source),
            string.format("Auto language: %s (raw=%s)", resolved, tostring(detectedRaw)))
    end

    return resolved
end

local function GetEffectiveLanguage()
    if Config.language == "zh" or Config.language == "en" then
        return Config.language
    end
    return DetectGameLanguage()
end

local TOAST_TEXT = {
    planet_unlock = {
        zh = { "跨星球自动解锁", "已切换星球，旧海拔锁定已解除" },
        en = { "Planet Changed", "Previous altitude lock cleared" },
    },
    fuse_blocked = {
        zh = { "球面整平已拦截", "海拔差超 100m（当前 %.1fm / 锁定 %.1fm），请按 %s 重锁" },
        en = { "Flatten Blocked", "Delta > 100m (cur %.1fm / lock %.1fm), press %s to relock" },
    },
    toggle_on_locked = {
        zh = { "球面整平：已开启", "已锁定海拔 R = %.2f m" },
        en = { "Spherical Flatten: ON", "Locked altitude R = %.2f m" },
    },
    toggle_on_auto = {
        zh = { "球面整平：已开启", "自动落笔海拔（按 %s 锁高）" },
        en = { "Spherical Flatten: ON", "Auto stroke altitude (%s to lock)" },
    },
    toggle_off = {
        zh = { "球面整平：已关闭", "已恢复原版整平手感" },
        en = { "Spherical Flatten: OFF", "Restored vanilla flattening" },
    },
    lock_cleared = {
        zh = { "海拔锁定：已解除", "下次整平将自动取落笔点海拔" },
        en = { "Altitude Lock: OFF", "Next stroke uses aim altitude" },
    },
    lock_fail_no_aim = {
        zh = { "海拔锁定失败", "未检测到瞄准点或角色位置，请进入存档后重试" },
        en = { "Altitude Lock Failed", "No aim or character position found" },
    },
    lock_fail_no_planet = {
        zh = { "海拔锁定失败", "未检测到当前星球球心" },
        en = { "Altitude Lock Failed", "Current planet center not found" },
    },
    lock_fail_invalid_r = {
        zh = { "海拔锁定失败", "计算海拔半径异常" },
        en = { "Altitude Lock Failed", "Invalid altitude radius" },
    },
    lock_on = {
        zh = { "海拔锁定：已锁定", "基准半径 R = %.2f m" },
        en = { "Altitude Lock: ON", "Target radius R = %.2f m" },
    },
    soil_on = {
        zh = { "土壤消耗：已开启", "按原版规则耗土、攒土与采矿" },
        en = { "Soil Use: ON", "Vanilla soil use & resource collection" },
    },
    soil_off = {
        zh = { "土壤消耗：已关闭", "免土壤模式（不耗土、不吸杂矿）" },
        en = { "Soil Use: OFF", "Free soil mode (no soil used or collected)" },
    },
}

ShowLocalizedToast = function(msgKey, badgeColor, soundEvent, pc, ...)
    local entry = TOAST_TEXT[msgKey]
    if not entry then return false end
    local lang = GetEffectiveLanguage()
    local pair = entry[lang] or entry.en
    local title = pair[1]
    local body = pair[2]
    if select("#", ...) > 0 then
        local okFmt, formatted = pcall(string.format, body, ...)
        if okFmt then
            body = formatted
        end
    end
    return ShowNativeToast(title, body, badgeColor, soundEvent, pc)
end

local function SetupHooks()
    -- 1. 客机预测防双倍发包标记：/Script/Astro.AstroPlayerController:ServerDoDeformation
    TryRegisterHook("ServerDoDeformation", "/Script/Astro.AstroPlayerController:ServerDoDeformation",
        function()
            if State.inSelfDeformCall then
                State.sawServerRpcInThisCall = true
            end
        end
    )

    -- 2. 笔划结束（仅在明确匹配当前客户端本地地形枪时重置 strokeRadius，避免联机队友松手误重置）
    TryRegisterHook("ServerEndDeforming", "/Script/Astro.DeformTool:ServerEndDeforming",
        function(Context)
            pcall(function()
                if State.radiusLocked or State.strokeRadius == nil then return end
                local ctxTool = UnwrapParam(Context)
                local localTool = GetLocalDeformTool(State.cachedPC)
                if IsValidUObject(ctxTool) and IsValidUObject(localTool) and SafeGetFullName(ctxTool) == SafeGetFullName(localTool) then
                    State.strokeRadius = nil
                end
            end)
        end
    )

    -- 3. 核心拦截点：/Script/Astro.DeformTool:HandleTerrainTool
    --    真实签名：(Controller, toolHit, ClickResult, startedInteraction, endedInteraction, isUsingTool, justActivated, canUse)
    TryRegisterHook("HandleTerrainTool", "/Script/Astro.DeformTool:HandleTerrainTool",
        function(Context, ControllerParam, ToolHitParam, ClickResultParam, StartedParam, EndedParam, IsUsingParam, JustActivatedParam, CanUseParam)
            local ok, err = pcall(function()
                local tool = UnwrapParam(Context)
                if not IsValidUObject(tool) then return end

                local controller = UnwrapParam(ControllerParam)
                if IsValidUObject(controller) then
                    -- 仅对当前客户端本地玩家生效，绝不干扰联机队友
                    if not IsLocalController(controller) then return end
                else
                    controller = GetLocalPlayerController()
                end

                -- 平时命中 O(1) 缓存仅 1 次 IsValid，切换存档后掏枪即刻重置旧锁高
                GetAstroGameState(controller)

                -- Pre-Hook 开头先记录上一帧留在 tool 上的 HitLocation / HitNormal
                local prevHitLoc = nil
                local prevHitNorm = nil
                pcall(function() prevHitLoc = SafeReadVec(tool.HitLocation) end)
                pcall(function() prevHitNorm = SafeReadVec(tool.HitNormal) end)

                local toolHit = UnwrapParam(ToolHitParam)

                -- 读取当前目标位置（优先 toolHit.ImpactPoint，回退 toolHit.Location、tool.HitLocation）
                local pos = nil
                local posSource = "none"
                if toolHit ~= nil then
                    pcall(function()
                        local ip = SafeReadVec(toolHit.ImpactPoint)
                        if ip and VecLen(ip) > 1.0 then
                            pos = ip
                            posSource = "toolHit.ImpactPoint"
                        end
                    end)
                    if not pos then
                        pcall(function()
                            local lo = SafeReadVec(toolHit.Location)
                            if lo and VecLen(lo) > 1.0 then
                                pos = lo
                                posSource = "toolHit.Location"
                            end
                        end)
                    end
                end
                if not pos and prevHitLoc and VecLen(prevHitLoc) > 1.0 then
                    pos = prevHitLoc
                    posSource = "tool.HitLocation"
                end

                -- 实时刷新瞄准点缓存，供 Home 精确锁高
                if pos and VecLen(pos) > 1.0 then
                    State.lastAimLocation = pos
                    State.lastAimClock = os.clock()
                end

                local started = (UnwrapParam(StartedParam) == true)
                local ended = (UnwrapParam(EndedParam) == true)
                local isUsing = (UnwrapParam(IsUsingParam) == true)
                local canUse = (UnwrapParam(CanUseParam) ~= false)

                if ended and not State.radiusLocked then
                    State.strokeRadius = nil
                    State.lastActiveDeformClock = 0
                    State.lastClientSubmitClock = 0
                end

                if not State.enabled or not pos or VecLen(pos) <= 1.0 then
                    if not State.enabled and State.brushMaterialStale and isUsing and canUse then
                        State.brushMaterialStale = false
                    end
                    return
                end

                -- 读取真实属性 Operation（仅整平类介入，其他操作 100% 原样放行）
                local opNum = nil
                pcall(function() opNum = SafeToNumber(tool.Operation) end)
                if opNum == nil or not FLATTEN_OPS[opNum] then
                    if State.brushMaterialStale and isUsing and canUse then
                        State.brushMaterialStale = false
                    end
                    return
                end

                local now = os.clock()

                -- 未锁高时：仅在空闲超时后重置 strokeRadius（避免单次拖动内频繁重置）
                if not State.radiusLocked and isUsing and (now - State.lastDeformClock) > STROKE_IDLE_RESET_SEC then
                    State.strokeRadius = nil
                    State.lastActiveDeformClock = 0
                    State.lastClientSubmitClock = 0
                end
                if isUsing or started then
                    State.lastDeformClock = now
                end

                -- 获取星球球心 C（优先 ASolarBody:GetCenter()）
                local center = GetPlanetCenter(pos, controller)
                if not center then
                    return
                end

                -- 计算单位天顶法线与等高球面投影点
                local v = VecSub(pos, center)
                local d = VecLen(v)
                if d < 1.0 then return end

                local newNormal = VecScale(v, 1.0 / d)
                local targetR = d
                if State.radiusLocked and State.lockedRadius and State.lockedRadius > 1.0 then
                    targetR = State.lockedRadius
                elseif isUsing or started then
                    if State.strokeRadius == nil then
                        State.strokeRadius = d
                        Log(string.format("HandleTerrainTool 新笔划自动基准半径 R = %.2f (cm) [op=%d src=%s]",
                            d, opNum, posSource),
                            string.format("New stroke R = %.2f", d))
                    end
                    targetR = State.strokeRadius
                end
                local newPos = VecAdd(center, VecScale(newNormal, targetR))

                -- 1) 改写 DeformTool 顶层真实属性 HitLocation / HitNormal 与 toolHit，保持准星圆环贴合球面预览
                local okToolL, modeToolL = SafeWriteVecField(tool, "HitLocation", newPos)
                local okToolN, modeToolN = SafeWriteVecField(tool, "HitNormal", newNormal)
                local okHitIP, modeHitIP = false, "skip"
                local okHitIN, modeHitIN = false, "skip"
                if toolHit ~= nil then
                    SafeWriteVecField(toolHit, "Location", newPos)
                    okHitIP, modeHitIP = SafeWriteVecField(toolHit, "ImpactPoint", newPos)
                    SafeWriteVecField(toolHit, "Normal", newNormal)
                    okHitIN, modeHitIN = SafeWriteVecField(toolHit, "ImpactNormal", newNormal)
                end

                -- 2) v0.6.0 核心：屏蔽原版 C++ 歪斜整平提交，房主直调权威入口，客机执行「本地预测 + 30Hz 节流同步 RPC」
                if isUsing and canUse then
                    -- 100 米物理差值熔断保护：防止误带旧星球/旧位置高度拉爆地形
                    if math.abs(d - targetR) > MAX_ALTITUDE_DELTA_CM then
                        if (now - State.lastFuseWarnClock) > 2.0 then
                            State.lastFuseWarnClock = now
                            Log(string.format(
                                "安全熔断: 当前半径 d=%.2fm 与目标 R=%.2fm 相差超过 100m，已拦截本次整平（请按 %s 重新锁高）",
                                d / 100.0, targetR / 100.0, Config.lockRadiusKeyDisplay
                            ), "FUSE: delta > 100m, skipped")
                            if ShowLocalizedToast then
                                ShowLocalizedToast(
                                    "fuse_blocked",
                                    ASTRO_COLOR.SafetyOrange,
                                    ASTRO_SOUND.Alert,
                                    controller,
                                    d / 100.0,
                                    targetR / 100.0,
                                    Config.lockRadiusKeyDisplay
                                )
                            end
                        end
                        pcall(function()
                            if IsUsingParam and IsUsingParam.set then IsUsingParam:set(false) end
                        end)
                        return
                    end

                    local fieldsMap, fieldCount = InspectDeformationParamsStruct(false)
                    local gs = GetAstroGameState(controller)
                    local pawn = GetLocalPawn(controller)

                    -- 始终先屏蔽原版歪斜整平（即使在客机节流跳过帧中也绝不漏出一帧歪斜土块）
                    local okSuppress, errSuppress = pcall(function()
                        if IsUsingParam and IsUsingParam.set then
                            IsUsingParam:set(false)
                        else
                            error("IsUsingParam.set unavailable")
                        end
                    end)
                    if started then
                        pcall(function()
                            if StartedParam and StartedParam.set then
                                StartedParam:set(false)
                            end
                        end)
                    end

                    -- 判定权威端（房主 / 单人）vs 联机客机
                    local isAuthority = true
                    local okAuth, authVal = pcall(function()
                        if IsValidUObject(controller) and controller.HasAuthority then
                            return controller:HasAuthority()
                        elseif IsValidUObject(gs) and gs.HasAuthority then
                            return gs:HasAuthority()
                        end
                        return true
                    end)
                    if okAuth and type(authVal) == "boolean" then
                        isAuthority = authVal
                    end

                    local dt = 0.016
                    if isAuthority then
                        -- 房主 / 单人：每帧平滑提交，dt 夹紧在 [0.005, 0.05]
                        if State.lastActiveDeformClock > 0 then
                            local diff = now - State.lastActiveDeformClock
                            if diff >= 0.005 and diff <= 0.05 then
                                dt = diff
                            elseif diff > 0.05 then
                                dt = 0.05
                            else
                                dt = 0.005
                            end
                        end
                        State.lastActiveDeformClock = now
                    else
                        -- 联机客机：30Hz RPC 节流（累积 dt，夹紧在 [0.016, 0.08]）
                        local accDt = (State.lastClientSubmitClock > 0) and (now - State.lastClientSubmitClock) or 1.0
                        local isNewStroke = started or (State.lastClientSubmitClock == 0) or (accDt > STROKE_IDLE_RESET_SEC)
                        if (not isNewStroke) and (accDt < CLIENT_SUBMIT_INTERVAL) then
                            -- 未满 33ms 节流间隔：继续屏蔽原版歪斜提交，等待累积后一次发包
                            return
                        end
                        if isNewStroke then
                            dt = 0.033
                        elseif accDt > 0.08 then
                            dt = 0.08
                        elseif accDt < 0.016 then
                            dt = 0.016
                        else
                            dt = accDt
                        end
                        State.lastClientSubmitClock = now
                        State.lastActiveDeformClock = now
                    end

                    local effectiveOp = opNum
                    local useToolInstigator = (State.consumeSoil == true)
                    local noResourceCollection = false
                    local sedAvail = nil

                    if useToolInstigator then
                        local isCreative = IsCreativeModeActiveSafe(gs)
                        if isCreative then
                            noResourceCollection = IsCreativeNoResourceCollection(controller)
                        else
                            local hasSoil
                            hasSoil, sedAvail = HasSoilForAdditiveFlatten(tool)
                            if not hasSoil then
                                if opNum == 2 then
                                    -- 原版生存空罐手感：仅削高攒土、不凭空填洼
                                    effectiveOp = 7
                                elseif opNum == 8 then
                                    -- 纯填土整平在无土时直接跳过提交（原版提交已屏蔽）
                                    return
                                end
                            end
                        end
                    end

                    local deformParams, scale, intensity, hardness, instTag = BuildDeformParamsTable(
                        fieldsMap, fieldCount, tool, pawn, newPos, newNormal, effectiveOp, dt, useToolInstigator, noResourceCollection
                    )

                    local okCall, errCall = false, "no_target"
                    local localOk, rpcOk = false, false
                    local callPath = "UNKNOWN"

                    -- 使用重入守卫包裹主动调用，防止自己 Hook 自己重复计算
                    State.inSelfDeformCall = true
                    State.sawServerRpcInThisCall = false
                    local okWrap, errWrap = pcall(function()
                        if isAuthority then
                            callPath = "HOST:DoDeformation"
                            if IsValidUObject(gs) then
                                okCall, errCall = pcall(function()
                                    gs:DoDeformation(deformParams, false)
                                end)
                                localOk = okCall
                            else
                                errCall = "no_gamestate"
                            end
                        else
                            -- 客机双通道：1) 先执行本地预测刷新客机视角体素 Mesh
                            if IsValidUObject(gs) then
                                local okL, errL = pcall(function()
                                    gs:DoDeformation(deformParams, false)
                                end)
                                localOk = okL
                                if not okL then
                                    errCall = "local:" .. tostring(errL)
                                end
                            else
                                errCall = "no_local_gamestate"
                            end

                            -- 2) 若 gs:DoDeformation 内部未顺带触发 ServerDoDeformation，再补发一次 RPC 同步给房主
                            if State.sawServerRpcInThisCall then
                                rpcOk = true
                                callPath = "CLIENT:LocalPredict(AutoRPC)"
                                okCall = localOk
                            else
                                callPath = "CLIENT:LocalPredict+ServerRPC"
                                if IsValidUObject(controller) and controller.ServerDoDeformation then
                                    local okR, errR = pcall(function()
                                        controller:ServerDoDeformation(deformParams)
                                    end)
                                    rpcOk = okR
                                    if not okR then
                                        errCall = tostring(errCall) .. "|rpc:" .. tostring(errR)
                                    end
                                else
                                    errCall = tostring(errCall) .. "|no_controller_rpc"
                                end
                                okCall = (localOk and rpcOk)
                            end
                        end
                    end)
                    State.inSelfDeformCall = false
                    if not okWrap then
                        okCall = false
                        errCall = "wrap:" .. tostring(errWrap)
                    end

                    if okCall then
                        if State.activeDeformLogCount < 10 then
                            State.activeDeformLogCount = State.activeDeformLogCount + 1
                            local opName = DEFORM_TYPE_NAMES[effectiveOp] or tostring(effectiveOp)
                            local sedStr = (type(sedAvail) == "number") and string.format("%.3f", sedAvail) or "n/a"
                            Log(string.format(
                                "主动 %s #%d [%s] ok=%s(L:%s R:%s) suppress=%s(%s) | soil=%s effOp=%d sed=%s inst=%s | d=%.2f->R=%.2f dt=%.3f s=%.1f i=%.2f h=%d mat=%s seq=%s | pos=%s n=%s | tool(%s/%s) hit(%s/%s)",
                                callPath, State.activeDeformLogCount, opName, tostring(okCall), tostring(localOk), tostring(rpcOk),
                                tostring(okSuppress), tostring(errSuppress),
                                tostring(useToolInstigator), effectiveOp, sedStr, tostring(instTag),
                                d, targetR, dt, scale, intensity, hardness, tostring(deformParams.MaterialIndex), tostring(deformParams.SequenceNumber),
                                FormatVec(newPos), FormatVec(newNormal),
                                tostring(okToolL), tostring(okToolN),
                                tostring(okHitIP), tostring(okHitIN)
                            ), string.format(
                                "%s #%d [%s] ok=%s(L:%s R:%s) soil=%s effOp=%d sed=%s inst=%s dt=%.3f mat=%s",
                                callPath, State.activeDeformLogCount, opName, tostring(okCall), tostring(localOk), tostring(rpcOk),
                                tostring(useToolInstigator), effectiveOp, sedStr, tostring(instTag), dt, tostring(deformParams.MaterialIndex)
                            ))
                        end
                    elseif (now - State.lastErrorLogClock) >= 2.0 then
                        State.lastErrorLogClock = now
                        local opName = DEFORM_TYPE_NAMES[effectiveOp] or tostring(effectiveOp)
                        Log(string.format(
                            "主动变形失败 %s [%s] err=%s (L:%s R:%s) | soil=%s effOp=%d inst=%s d=%.2f->R=%.2f dt=%.3f seq=%s",
                            callPath, opName, tostring(errCall), tostring(localOk), tostring(rpcOk),
                            tostring(useToolInstigator), effectiveOp, tostring(instTag), d, targetR, dt, tostring(deformParams.SequenceNumber)
                        ), string.format(
                            "FAIL %s [%s] err=%s",
                            callPath, opName, tostring(errCall)
                        ))
                    end
                end
            end)
            if not ok then
                Log("HandleTerrainTool Hook 异常: " .. tostring(err),
                    "ERR HandleTerrainTool: " .. tostring(err))
            end
        end
    )
end

-- ============================================================
-- 热键防抖与处理函数
-- ============================================================
local KEY_DEBOUNCE_SEC = 0.25

local function CheckKeyDebounce(keyName)
    local now = os.clock()
    local prev = State.lastKeyClock[keyName] or -10
    if (now - prev) < KEY_DEBOUNCE_SEC then
        return false
    end
    State.lastKeyClock[keyName] = now
    return true
end

local function ToggleEnabled()
    if not CheckKeyDebounce("toggle") then return end
    ExecuteInGameThread(function()
        SetupHooks() -- 确保延迟加载场景下所有 Hook 已就绪
        local pc = GetLocalPlayerController()
        GetAstroGameState(pc)
        State.enabled = not State.enabled
        if not State.radiusLocked then
            State.strokeRadius = nil
        end
        if State.enabled then
            State.activeDeformLogCount = 0
            State.lastActiveDeformClock = 0
            State.lastClientSubmitClock = 0
            InspectDeformationParamsStruct(false)
            Log(string.format("连续球面整平已【开启】(%s)", Config.toggleKeyDisplay),
                string.format("Spherical Flatten: ON (%s)", Config.toggleKeyDisplay))
            if State.radiusLocked and State.lockedRadius then
                ShowLocalizedToast("toggle_on_locked", ASTRO_COLOR.GoGreen, ASTRO_SOUND.Enable, pc, State.lockedRadius / 100.0)
            else
                ShowLocalizedToast("toggle_on_auto", ASTRO_COLOR.GoGreen, ASTRO_SOUND.Enable, pc, Config.lockRadiusKeyDisplay)
            end
        else
            Log(string.format("连续球面整平已【关闭】(%s)，已恢复原版行为", Config.toggleKeyDisplay),
                string.format("Spherical Flatten: OFF (%s)", Config.toggleKeyDisplay))
            ShowLocalizedToast("toggle_off", ASTRO_COLOR.SilverGray, ASTRO_SOUND.Disable, pc)
        end
    end)
end

local function ToggleRadiusLock()
    if not CheckKeyDebounce("lock") then return end
    ExecuteInGameThread(function()
        SetupHooks()
        local pc = GetLocalPlayerController()
        GetAstroGameState(pc)
        if State.radiusLocked then
            State.radiusLocked = false
            State.lockedRadius = nil
            State.strokeRadius = nil
            Log(string.format("基准海拔锁定已【解除】(%s)，下次整平将自动取落笔点海拔", Config.lockRadiusKeyDisplay),
                string.format("Altitude Lock: UNLOCKED (%s)", Config.lockRadiusKeyDisplay))
            ShowLocalizedToast("lock_cleared", ASTRO_COLOR.SilverGray, ASTRO_SOUND.Unlock, pc)
            return
        end

        local pos, src = SampleAimLocation(pc)
        if not pos then
            Log("锁高失败: 未能获取到地形工具瞄准点或玩家位置，请进入存档后重试",
                "Altitude Lock FAILED: no aim/pawn position")
            ShowLocalizedToast("lock_fail_no_aim", ASTRO_COLOR.AlertRed, ASTRO_SOUND.Alert, pc)
            return
        end

        local center, planetName = GetPlanetCenter(pos, pc)
        if not center then
            Log("锁高失败: 未能获取到当前所在星球 SolarBody 球心",
                "Altitude Lock FAILED: no SolarBody center")
            ShowLocalizedToast("lock_fail_no_planet", ASTRO_COLOR.AlertRed, ASTRO_SOUND.Alert, pc)
            return
        end

        local r = VecDist(pos, center)
        if r < 1.0 then
            Log("锁高失败: 计算海拔半径异常 r=" .. tostring(r),
                "Altitude Lock FAILED: invalid radius")
            ShowLocalizedToast("lock_fail_invalid_r", ASTRO_COLOR.AlertRed, ASTRO_SOUND.Alert, pc)
            return
        end

        State.radiusLocked = true
        State.lockedRadius = r
        State.strokeRadius = r
        Log(string.format(
            "基准海拔已【锁定】(%s) R = %.2f (cm) | 来源=%s | 采样点=%s | 星球=%s | 球心=%s",
            Config.lockRadiusKeyDisplay, r, tostring(src), FormatVec(pos), tostring(planetName), FormatVec(center)
        ), string.format("Altitude Lock: LOCKED R = %.2f (%s)", r, tostring(src)))
        ShowLocalizedToast("lock_on", ASTRO_COLOR.OxygenBlue, ASTRO_SOUND.Lock, pc, r / 100.0)
    end)
end

local function ToggleSoilConsumption()
    if not CheckKeyDebounce("soil") then return end
    ExecuteInGameThread(function()
        SetupHooks()
        local pc = GetLocalPlayerController()
        GetAstroGameState(pc)
        State.consumeSoil = not State.consumeSoil
        State.activeDeformLogCount = 0
        if State.consumeSoil then
            Log(string.format("土壤消耗模式已【开启】(%s)：按原版耗土、攒土与采矿", Config.soilToggleKeyDisplay),
                string.format("Soil consumption: ON (%s)", Config.soilToggleKeyDisplay))
            ShowLocalizedToast("soil_on", ASTRO_COLOR.GoGreen, ASTRO_SOUND.Enable, pc)
        else
            Log(string.format("土壤消耗模式已【关闭】(%s)：免土壤模式（不耗土、不吸杂矿）", Config.soilToggleKeyDisplay),
                string.format("Soil consumption: OFF (%s)", Config.soilToggleKeyDisplay))
            ShowLocalizedToast("soil_off", ASTRO_COLOR.GoldenYellow, ASTRO_SOUND.Disable, pc)
        end
    end)
end

-- ============================================================
-- 初始化入口
-- ============================================================
RotateLogIfNeeded()
LoadUserConfig()
Log(string.format("%s v%s 已加载 | lang=%s | soil=%s soilKey=%s | %s=开关 %s=锁高 | 日志: %s",
    MOD_NAME, MOD_VERSION, Config.language,
    tostring(Config.consumeSoil), Config.soilToggleKeyDisplay,
    Config.toggleKeyDisplay, Config.lockRadiusKeyDisplay, LOG_PATH),
    string.format("Loaded v%s (lang=%s, soil=%s, soilKey=%s, Toggle=%s, Lock=%s)",
        MOD_VERSION, Config.language,
        tostring(Config.consumeSoil), Config.soilToggleKeyDisplay,
        Config.toggleKeyDisplay, Config.lockRadiusKeyDisplay))
for _, w in ipairs(Config.warnings) do
    Log("配置提示: " .. w, "Config WARN: " .. w)
end

SetupHooks()

-- 注册热键（Key 为 UE4SS C++ 内置全局枚举）
if Config.toggleKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.toggleKeyCode, ToggleEnabled)
end
if Config.lockRadiusKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.lockRadiusKeyCode, ToggleRadiusLock)
end
if Config.soilToggleKeyCode ~= nil then
    pcall(RegisterKeyBind, Config.soilToggleKeyCode, ToggleSoilConsumption)
end

-- 兼容存档中途按 Ctrl+R 热重载：初始化时静默建立一次当前 GameState 基准（不再挂全局 NotifyOnNewObject）
pcall(function() GetAstroGameState(GetLocalPlayerController()) end)
