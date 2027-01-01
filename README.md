# 异星探险家 平地工具 · SphericalFlatten

### Astroneer Spherical Flatten Tool

《异星探险家》（Astroneer 1.47.12.0 Shipping / UE 4.27 / UE4SS v4.0.0）的**连续等高球面整平** UE4SS 模组。

与 3D 歌词项目完全独立：本仓库只包含平地工具 `SphericalFlatten`，不包含任何歌词模组文件；3D 歌词仓库见 [AstroneerLyric3D](https://github.com/RongYing54/AstroneerLyric3D)。

## 功能

- **连续等高球面整平**：围绕当前星球的球心，在球面上进行等高整平，适合行星表面的平整建造。
- **一键总开关**：默认 `XBUTTON_ONE`（鼠标侧键 1，可在 `config.lua` 修改）。
- **锁定/解锁基准海拔半径 R**：默认 `HOME`，锁定当前地形工具瞄准点的球心距离作为平整高度。
- **土壤消耗模式**：`consumeSoil = true` 时遵循原版耗土/攒土规则；设为 `false` 为免土壤模式；还可为 `soilToggleKey` 绑定切换热键。
- **官方原生 Toast 提示与 UI 音效**：中英双语自动识别游戏语言。
- **单人 / 联机支持**：支持单人、联机房主、联机客机本地加载（仅房主安装时队友也可看到同步地形）。
- **安全设计**：不修改游戏资源包与存档格式；跨星球/切档有防护；日志轮转阈值 512KB。

## 目录

```
SphericalFlatten/
  Scripts/main.lua          # 入口加载器：拼接并运行三段脚本
  Scripts/main.part1.lua    # 原始主逻辑 1/3（约 23KB）
  Scripts/main.part2.lua    # 原始主逻辑 2/3（约 26KB）
  Scripts/main.part3.lua    # 原始主逻辑 3/3（约 31KB）
  config.lua                # 用户配置
  enabled.txt               # UE4SS 模组启用标记
mods.txt                    # UE4SS mods.txt 示例（包含 SphericalFlatten : 1）
```

> 说明：原始 `main.lua` 约 86KB，为通过 GitHub 网页连接器上传，按行完整拆为 `main.part1/2/3.lua`（三段均为原始脚本逐字节分片），入口 `main.lua` 在运行时按顺序拼接并以原脚本源名执行，功能与原始单文件版本一致。

## 安装

1. 将 `SphericalFlatten` 文件夹放到：
   `...\ASTRONEER\Astro\Binaries\Win64\ue4ss\Mods\SphericalFlatten\`
   注意 `Scripts` 目录下必须有 `main.lua` 以及 `main.part1.lua`、`main.part2.lua`、`main.part3.lua` 四个文件。
2. 确认 `ue4ss\Mods\mods.txt` 中包含：
   ```
   SphericalFlatten : 1
   ```
3. 启动游戏并载入存档。

## 配置 `config.lua`

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `language` | `"auto"` | Toast 语言：`auto` 跟随游戏 / `en` 英文 / `zh` 中文 |
| `toggleKey` | `"XBUTTON_ONE"` | 球面整平总开关按键（鼠标侧键 1） |
| `lockRadiusKey` | `"HOME"` | 锁定/解锁当前基准海拔半径 R |
| `consumeSoil` | `true` | 是否按原版规则消耗/收集土壤（`false` 为免土壤模式） |
| `soilToggleKey` | `""` | 游戏内切换土壤模式按键（默认禁用，可设 `"END"` 等） |

常见 UE4SS 键名：`F1..F12`、`XBUTTON_ONE` / `XBUTTON_TWO`、`HOME` / `END` / `INS`、`NUM_ZERO..NUM_NINE`、`A..Z` 等。

修改后保存，在游戏中按 `Ctrl+R` 热重载（需在 UE4SS 设置中开启 `EnableHotReloadSystem = 1`）或重启游戏生效。

## 版本

- **v0.9.0**：连续等高球面整平、锁高、土壤模式与官方 Toast/音效；兼容 Astroneer 1.47.12.0 + UE4SS v4.0.0。

## 说明

本项目不包含游戏本体资源；仅通过游戏内已加载的类/函数与原生 UI 通知接口实现功能。请勿用于破坏多人游戏公平性。
