# TERM-cjk-garble-fix 执行结果报告

- **任务**：`TERM-cjk-garble-fix`（P0 AI 终端粗体 / 斜体 CJK 渲染乱码结构性修复）
- **分支 / 基线**：`swarm-cjk-garble-fix-b541b3b4`（base `c6db4e22`）
- **Codex 6.3 审查结论**：`VERDICT: APPROVE (P0: 0 | P1: 0 | P2: 0)`（[`docs/refactor/dispatch/TERM-cjk-garble-fix-review-codex.last.md`](../dispatch/TERM-cjk-garble-fix-review-codex.last.md)，历经 R1 `0/0/4` → R2 `0/0/2` → R3 `0/0/0` 收敛）

---

## 1. 做了什么（结构性修复）

### Plan A — 全链路保留真实 `CTFont` 身份，彻底移除按 PostScript 名重建字体
1. **公开契约与统一量化倍率**（`TerminalRenderSceneContracts.swift`）：
   - 新增不可变 `public final class TerminalGlyphFont: Hashable, @unchecked Sendable`（`#if canImport(CoreText)`），强持有真实 run `CTFont`，构造时预计算 `cachedCFHash = CFHash(ctFont)` 与派生 `isColorHint`；`==` 采用 `lhs === rhs || CFEqual(lhs.ctFont, rhs.ctFont)` 严格满足 `Hashable` 不变量。
   - `TerminalLogicalGlyphKey.fontGlyph` 迁移为 `.fontGlyph(font: TerminalGlyphFont, scaleMilli: Int, glyphID: UInt16)`，移除 `fontPostScriptName`、`scaledPointSizeMilli` 及冗余 `isColorHint`。
   - 新增共享倍率量化入口 `TerminalLogicalGlyphKey.quantizedScaleMilli(for:)` 与 `TerminalLogicalGlyphKey.scale(fromScaleMilli:)`，供行整形、块光标、IME 预编辑与图集光栅器共用同一倍率来源。
2. **字体驻留与整形缓存**（`TerminalFontCache.swift`、`TerminalCoreTextShaper.swift`）：
   - 在 `TerminalFontCache` 既有 256 槽有界缓存中驻留 `TerminalGlyphFont`（`ObjectIdentifier` + `cached.ctFont === font` 防止指针 ABA 复用），零新增全局表。
   - `TerminalShapedGlyphRun` 与 `TerminalCoreTextShaper.CacheKey` 改用 `TerminalGlyphFont`；实测确认 `CFEqual` 严格区分不同 cascade 列表、顺序及字号，消除相同主字体名/字号但不同 fallback 时的缓存碰撞，沿用既有 2048 槽 ring 淘汰。
3. **统一光栅器 CTM 缩放与图集解析**（`CoreTextGlyphRasterizer.swift`、`TerminalGlyphAtlasManager.swift`、`TerminalRowShaper.swift`、`TerminalOverlayBuilder.swift`、`TerminalIMEGeometryBuilder.swift`）：
   - `CoreTextGlyphRasterizer.rasterize(font:glyph:scale:)` 直接接收原始未缩放 run `CTFont` 与显式 `scale`，计算精确带 1px 抗锯齿边界的像素包围盒 `left = floor(B.minX * s) - 1`、`bottom = floor(B.minY * s) - 1`、`right = ceil(B.maxX * s) + 1`、`top = ceil(B.maxY * s) + 1`，先 `translateBy(-left, -bottom)` 再 `scaleBy(s, s)` 在 `.zero` 处绘制，不二次缩放 `origin`/`baseline`/`bearing`/`fitBox`。
   - 四个生成位置（`TerminalRowShaper` 批量/独立路径、`TerminalOverlayBuilder`、`TerminalIMEGeometryBuilder`）全部迁移为 `.fontGlyph(font:scaleMilli:glyphID:)` 并统一使用量化后的 `glyphScale`。
   - 独立验证 Plan A：即使直接传入系统隐藏点前缀字体 `.PingFangUITextSC-Bold` / `.PingFangUITextSC-Semibold`，图集读回像素与 `CTFontDrawGlyphs(runFont)` 逐字节完全一致。

### Plan B — 修正 `TerminalFontCache.buildFont` 构造顺序与 Fallback 字重匹配
- 将 `TerminalFontCache.buildFont` 重构为统一三步流水线：`resolveBaseFont → resolveStyledVariant → attachCascade`（先应用粗体/斜体特征并保留既有降级顺序，再统一挂载 cascade）。
- 在 `attachCascade` / `resolveFallbackDescriptor` 中依据主字体样式特征与请求的 `(isBold, isItalic)`，通过 `CTFontDescriptorCreateCopyWithSymbolicTraits` + `CTFontDescriptorCreateMatchingFontDescriptor(..., mandatory: [family, traits])` 派生同族同样式 fallback descriptor（降级顺序：组合特征 → 粗体 → 斜体 → 基础 family descriptor），从而：
  - 系统等宽字体粗体/斜体/粗斜体均不再丢失自定义 `"PingFang SC"` cascade（彻底消除 `.PingFangUITextSC-*` 回退）；
  - 粗体与粗斜体中文稳定命中 `PingFangSC-Semibold`（不掉回 `PingFangSC-Regular`）；
  - `Apple Color Emoji`、`Apple Symbols`、无斜体的 `PingFang SC` 与无粗体的 `Monaco` 均安全优雅降级，不串族。

---

## 2. 改动文件清单（11 改动 + 3 新增测试 + 2 文档，单文件均 ≤ 500 行）

| 文件 | 行数 | 角色 |
|---|---:|---|
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalRenderSceneContracts.swift` | 476 | `TerminalGlyphFont` + `.fontGlyph(font:scaleMilli:glyphID:)` + 共享倍率量化 |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalFontCache.swift` | 212 | `glyphFont(for:)` 驻留 + `resolveBaseFont → resolveStyledVariant → attachCascade` + fallback 样式匹配 |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalCoreTextShaper.swift` | 139 | `TerminalShapedGlyphRun.font` + `CacheKey.font`（cascade 非碰撞） |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalRowShaper.swift` | 491 | 批量与独立字形发射迁移 + 统一 `glyphScale` |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalOverlayBuilder.swift` | 280 | 块光标字形发射迁移 + 统一 `glyphScale` |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Model/TerminalIMEGeometryBuilder.swift` | 411 | IME 预编辑字形发射迁移 + 统一 `glyphScale` |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Metal/TerminalGlyphAtlasManager.swift` | 453 | 删除按名解析与独立字体缓存，直连 `CoreTextGlyphRasterizer.rasterize(font:glyph:scale:)` |
| `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/CoreTextGlyphRasterizer.swift` | 91 | 显式 `scale` + 精确 `floor/ceil` 像素边界 + CTM 绘制 |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalGraphicsLigaturesAndSearchTests.swift` | 319 | 迁移光栅器与 `.fontGlyph` 调用 |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalMetalRendererTests.swift` | 429 | 迁移 `.fontGlyph` 调用 |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRowModelTests.swift` | 419 | 迁移 `.fontGlyph` 模式匹配与字号/倍率断言 |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalCJKFontIdentityTests.swift` | 449 | 新增：Plan B 字体/字重、`TerminalGlyphFont` Hashable、shaper cascade 非碰撞、分数倍率一致性、斜体负 bearing、Emoji `sbix` 锐度、静态守卫 |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalCJKMetalRenderingTests.swift` | 454 | 新增：隐藏 `.PingFangUITextSC-*` 图集逐字节一致、四样式离屏 Metal 独立参考图与真实 GPU 扣背墨量对照、3,000×3 CJK 图集压力测试 |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalCJKFallbackAndLifecycleTests.swift` | 370 | 新增：真实 Nerd Font PUA 优先级、跨样式连字对照、分路径自然淘汰生命周期（shaper ring / Row LRU / atlas reset / overflow / device invalidation）、AI-TUI 分片字节流一致性 |

---

## 3. 删除符号与零命中验证

已删除符号：
- `TerminalFontCache.FontIdentity`、`TerminalFontCache.IdentityEntry`、`TerminalFontCache.identityCache`、`TerminalFontCache.identity(for:)`、`TerminalFontCache.scaledPointSizeMilli(for:scale:)`
- `TerminalGlyphAtlasManager.FontCacheKey`、`TerminalGlyphAtlasManager.fontCache`、`TerminalGlyphAtlasManager.resolveCTFont(postScriptName:scaledPointSizeMilli:)`
- `TerminalLogicalGlyphKey.fontGlyph`、`TerminalShapedGlyphRun`、`TerminalCoreTextShaper.CacheKey` 及全部发射器/测试中的 `fontPostScriptName` 与 `scaledPointSizeMilli`

零命中验证命令：
```sh
/usr/bin/grep -rnE "fontPostScriptName|scaledPointSizeMilli|resolveCTFont|FontCacheKey|FontIdentity" \
  Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal
# 结果：0 hits（同时由 TerminalCJKFontIdentityTests.testStaticGuardZeroNameBasedFontReconstructionInRenderingAndMetal 持续守护；
# Apple/Rendering 与 Apple/Metal 中仅 TerminalFontCache.swift 保留 1 处 Menlo-Regular 兜底 CTFontCreateWithName）。
```

---

## 4. 测试与验证摘要（RED → GREEN）

### 4.1 实测探针（Codex P1-1 / P1-2）
- **Apple Color Emoji `sbix` CTM 锐度**：`😀`、`🚀`、`👍🏽`、`👨‍👩‍👧‍👦`、`🇨🇳`、`❤️` 在 `13pt@2x`、`24pt@2x`、`24pt@3x` 下与原生 `CTLineDraw` 逐字节完全一致（`maxDiff = 0`），高频 Laplacian 锐度为 1x 放大图的 **1.56x–2.55x**，外框 1px 透明无裁剪。
- **`CFEqual` / `CFHash`**：不同 cascade 列表/顺序/字号的 `CTFont` 返回 `CFEqual == false`，等价字体返回 `CFEqual == true` 且 `CFHash` 一致。

### 4.2 RED 复现（修改生产代码前，基线 `c6db4e22`）
```sh
EXTERNAL_TOOLCHAINS_DIR=... swift test --disable-sandbox --package-path Packages/SwiftTerm --filter TerminalCJKFontIdentityTests
```
结果：**3/3 FAILED（10 failures）**，精确复现：
- CoreText 日志：`Client requested name ".PingFangUITextSC-Bold", it will get TimesNewRomanPSMT rather than the intended font.`
- 图集尺寸/像素错乱：`("15") is not equal to ("24")`、`("21") is not equal to ("26")`（Times 错字）；
- `TerminalFontCache` 粗体/斜体/粗斜体全部掉回 `.PingFangUITextSC-Semibold` / `.PingFangUITextSC-Regular`；
- `TerminalCoreTextShaper` 不同 cascade 碰撞返回相同 `PingFangSC-Regular`。

### 4.3 GREEN 验证（无头门禁 + TSan + 三端构建）
1. **标准检查 + 全量 Swift 包测试**：
   - `./scripts/test-all.sh --only standards,swift`（[summary.txt](file:///Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-cjk-garble-fix-b541b3b4/.build/test-all/20261226-192831-65931/summary.txt)）：**EXIT 0 (`verdict PARTIAL`)**
     - `apple-standards` / `data-isolation` / `unwired-hooks` / `go-file-size`：全 **PASS**
     - `swift-sshmonkit`：**1256 passed, 0 failed, 2 skipped**（含必跑真实 netd 用例 `testPlanPTYRoundTripAndExecAgainstRealNetd` **PASS**）
     - `swift-swiftterm`：**328 passed, 0 failed, 7 opt-in bench skipped**
   - R3 测试补强后复跑 `./scripts/test-all.sh --only standards,swift-swiftterm`（[summary.txt](file:///Users/y/.gemini/antigravity-cli/worktrees/b2373fa2-f118-4d6c-a684-239c21dac7d7/swarm-cjk-garble-fix-b541b3b4/.build/test-all/20261226-193554-96431/summary.txt)）：**EXIT 0 (`verdict PARTIAL`)** — `standards` 全 **PASS**，`swift-swiftterm` **328 passed, 0 failed, 7 skipped**。
2. **TSan (`--sanitize=thread`)**：
   - `TerminalCJKFontIdentityTests`（7/7）与 `TerminalCJKMetalRenderingTests`（4/4，含 9,000 CJK 图集压力与离屏 Metal）：**全绿，0 data races**。
3. **三端无头 `xcodebuild build-for-testing`**：
   - macOS Direct (`SSHMON_MAS_BUILD=NO`, `CODE_SIGNING_ALLOWED=NO`)：`** TEST BUILD SUCCEEDED **`
   - macOS MAS (`SSHMON_MAS_BUILD=YES`, `CODE_SIGNING_ALLOWED=NO`)：`** TEST BUILD SUCCEEDED **`
   - iOS Simulator (`scheme SSHMonIOS`, `generic/platform=iOS Simulator`, `CODE_SIGNING_ALLOWED=NO`)：`** TEST BUILD SUCCEEDED **`

---

## 5. 自查（对照 `AGY-CODE-RULES.md` 第 2 节与加锁纪律）

- **绕过所有权**：无（零 `objc_setAssociatedObject`、零全局注册表/单例缓存、零 swizzle/反射；`TerminalGlyphFont` 仅由既有渲染线程缓存 `TerminalFontCache` 驻留）。
- **豁免与特例**：无（零 `.PingFang`/`AppleColorEmoji` 字体名特判、零测试专有生产分支、零条件开关）。
- **事后对账**：无。
- **可选依赖 + 回退 / 双路径**：无（旧按名解析路径及死符号已全部删除，光栅器仅保留唯一显式 `scale` 路径）。
- **吞错**：无（生产与测试代码均零 `try?`、零空 `catch`）。
- **暂态拼凑**：无。
- **测试补丁**：无（零 `sleep`/`Task.yield()`，全部为确定性 CoreText / Metal 离屏像素 / 弱引用生命周期 / 静态源码断言）。
- **锁纪律**：本卡未新增或修改任何锁体；`TerminalFontCache`、`TerminalCoreTextShaper`、`TerminalGlyphAtlasManager` 保持原有单线程（渲染线程）所有权，锁内零 CoreText / `CFEqual` 调用。

---

## 6. 质询 / 未完成项（范围外由统筹门禁承接）

1. **设计 P2-2（App 侧独立基础字体解析器）**：`App/macOS/Terminal/TerminalView/MacTerminalAppearanceProvider.swift:232` 与 `App/macOS/Terminal/TerminalView/SSHTerminalAppearance.swift:204` 不在本次 11 文件白名单内，且无 cascade 丢失与 glyph-ID 错配缺陷，按设计审查约定留待统筹统一登记。
2. **全量双轨门禁 & 实机/GUI 验收**：本卡严格遵循无头约束未跑 macOS GUI `xcodebuild test` 及 iOS 模拟器 GUI 套件；完整 Direct / MAS `./scripts/test-all.sh`、iOS Simulator 实跑与 `HandsOnSignedE` 实机验收待合并后由统筹统一执行。
