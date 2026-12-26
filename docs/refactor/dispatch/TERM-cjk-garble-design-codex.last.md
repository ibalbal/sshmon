VERDICT: REVISE_DESIGN — P0: 0 / P1: 2 / P2: 2

**方案 A 的根因判断成立，保留原始 run `CTFont` 是正确的结构性修复方向。方案 B 有合理依据，但尚不能证明其视觉语义安全。** 当前方案缺少光栅器层面的完整迁移设计，以及 fallback 字重的确定性验收，暂不建议原样派发。

计数针对待审设计，原始中文乱码仍按用户指定的 P0 缺陷处理。已核对基线 `c6db4e22`，指定文件与基线一致。本次严格限于指定文件，只读审查，未运行实验或修改代码。

| 等级 | 发现 | 处置 |
|---|---|---|
| P1-1 | CTM 缩放尚未闭合实际光栅器的度量、绘制与 Emoji 验证 | 补齐光栅器设计和像素验收 |
| P1-2 | traits → cascade 无法保证中文粗体语义 | 分离 A/B，验证真实 fallback run |
| P2-1 | 字体身份、缓存边界及公开契约尚未定义完整 | 明确唯一所有者、等价规则与容量 |
| P2-2 | macOS 度量与渲染存在独立字体解析路径 | 登记并验证度量一致性 |

## Q1 — CTM 缩放与光栅化正确性

### 1. 根因成立，但光栅化迁移缺了一层

`TerminalCoreTextShaper.swift:99–106,117–125` 已取得实际 run font，却只输出名称、字号和颜色提示。`TerminalGlyphAtlasManager.swift:245–247,457–466` 随后按名称创建另一份字体。

这个路径确实破坏了 **glyph ID 必须与产生它的字体实例对应** 的不变量。即使两个字体名称相同，variation、字体矩阵等信息也可能已经丢失。

具体 `.PingFangUITextSC-*` 被重新解析为 `TimesNewRomanPSMT` 的结果属于提供的实测诊断，指定源码能够证明错误机制，无法独立证明该系统版本的具体回退结果。

**P1-1：当前文件集合不能完成所述 CTM 改造。**

`TerminalGlyphAtlasManager.swift:70,247–257` 实际委托给 `CoreTextGlyphRasterizer.rasterize(font:glyph:)`，随后直接使用返回的 bitmap 和 bearing。Manager 自己没有创建绘图上下文，也没有计算 bbox。

光栅器定义文件不在白名单中。因此，无法核实其现有 padding、坐标翻转、文字矩阵、彩色位图和像素格式实现。只修改 Manager 并传入原始字号字体，会存在直接生成低分辨率位图的风险。

### 2. 推荐的统一像素几何

保留原始 run `CTFont`，让唯一光栅器接收显式 `scale`，统一完成以下计算。

设原始字体下的 bounding rect 为 `B`，倍率为 `s`，像素 padding 为 `p`。

```swift
left   = floor(B.minX * s) - p
bottom = floor(B.minY * s) - p
right  = ceil(B.maxX * s) + p
top    = ceil(B.maxY * s) + p

width  = right - left
height = top - bottom
bearing = (left, bottom)
```

在不翻转的底部原点坐标系下，绘制变换应满足：

```text
devicePoint = glyphPoint × s − (left, bottom)
```

可以采用先按像素平移、再缩放 CTM、在零点绘制原始 glyph 的方式。若现有光栅器采用翻转坐标系，则须在其唯一坐标转换入口处理。

**反例：** `B.minX = -0.4`、`B.maxX = 5.4`、`s = 2`。正确像素范围为 `[-1, 11)`，宽度 12。直接计算 `ceil(B.width * s)` 再独立取整原点，不能普遍保证覆盖两侧边界。负 bearing、斜体越界以及组合附标尤其容易暴露此问题。

必须保持以下现有契约：

- `TerminalRenderSceneContracts.swift:56–64,67–84`：origin 已是像素单位的 pre-bearing 坐标，Metal 层负责量化和添加 bearing。
- `TerminalRowShaper.swift:396–402,462–464`：baseline 和 run position 已乘 scale。
- `TerminalOverlayBuilder.swift:244–253`、`TerminalIMEGeometryBuilder.swift:360–377`：光标和输入法同样已转换到像素空间。

因此，**不得二次缩放 origin、baseline、bearing 或 fitBox**。padding 也应保持像素单位。保留 placement 阶段的 `allowSubpixel`、DEC 和裁剪语义。

### 3. Apple Color Emoji 与 optical variant

**不能从指定源码断言 CoreText 的 `sbix` strike 选择只取决于字号，或一定考虑 CTM。** 当前文件没有 strike 选择实现，也没有对应的图像质量实验。

工程建议如下。

| 做法 | 审查结论 |
|---|---|
| 原始 run font + CTM + `CTFontDrawGlyphs` | 首选，保持原始字形身份，须实测 Retina 彩色位图 |
| `CTFontCreateCopyWithAttributes` 改字号 | 不作为默认路径，存在重新选择 optical variant 的风险 |
| 通过 descriptor 重建 | 无法提供原始 run 身份保证 |
| `CTFontCopyGraphicsFont` + `CGContextSetFont` | 可辅助诊断字体身份，不足以证明彩色 glyph 与 CoreText 绘制等价 |
| 字体矩阵缩放 | 需要重新验证 bbox、字体矩阵及彩色位图行为，没有必要另建第二条常驻路径 |

必须以同一系统、同一实际 run、同一字号的原生 CoreText 高分辨率绘制结果作为对照，比较 `13pt@2x`、`24pt@2x`、`24pt@3x` 的彩色、边缘细节、覆盖范围和裁剪。

如果 CTM 实测模糊，应回到光栅器统一解决，禁止添加 `.PingFang`、`AppleColorEmoji` 名称特判或新旧路径开关。

---

## Q2 — 生命周期、Hashable、有界化与锁

### 1. `TerminalGlyphFont` 可以成立，但需要收紧语义

`TerminalRenderSceneContracts.swift:168–178,292–294` 明确要求跨线程传递不可变、可共享的场景数据。

建议使用仅持有不可变字体和预计算信息的 `public final class TerminalGlyphFont`。初始化和底层字体访问权限可以保持模块内部。先检查目标 SDK 能否采用编译器验证的 `Sendable`，确有必要时才将 `@unchecked Sendable` 限定在这个包装类型。

允许跨线程共享不可变 `CTFont`，不要把 `CTRun`、`CTLine`、绘图上下文、可变 descriptor 或缓存所有者一并传入。

`Hashable` 可采用以下规则：

```swift
static func == (lhs: TerminalGlyphFont,
                rhs: TerminalGlyphFont) -> Bool {
    lhs === rhs || CFEqual(lhs.font, rhs.font)
}

func hash(into hasher: inout Hasher) {
    hasher.combine(cachedCFHash)
}
```

其中 `cachedCFHash = CFHash(font)`。

这满足相同 CF 等价关系对应相同哈希值的要求。禁止 `CFEqual` 配合 `ObjectIdentifier` 哈希，否则两个不同地址但 CF 相等的对象会违反 `Hashable`。

**更重要的反例是缓存语义。** `TerminalCoreTextShaper.swift:27–32,59–67` 当前缓存键只有名称、字号、连字开关与文本。两个相同主字体、不同 fallback 顺序的配置可能错误命中相同整形结果。

建议明确区分：

- **整形键**使用实际输入字体身份，并确保不同 cascade、variation、特性配置不会错误合并。若无法证明 `CFEqual` 覆盖全部整形属性，采用持有强引用的实例身份键，或纳入现有配置值。
- **图集键**使用实际 run 字体、设备倍率、glyph ID。
- `isColorHint` 由包装字体派生。`TerminalGlyphAtlasManager.swift:245,257` 已忽略传入 hint，并使用实际 bitmap 的 `isColor`。建议从图集键删除冗余 hint，保留布局和着色所需的派生属性。

### 2. 删除 `scaledPointSizeMilli`，保留独立倍率

**应删除。** 原始字号已经包含于 `CTFont`，重复保存乘积会制造第二份状态。

推荐契约为：

```swift
case fontGlyph(
    font: TerminalGlyphFont,
    scaleMilli: Int,
    glyphID: UInt16
)
```

例如 `13pt@2x` 与 `26pt@1x` 即使同为 26 像素，也不能预设具有相同的 optical variant 和字形度量。

倍率换算应集中为一个实现，四个生成位置共用。若运行时允许非千分位倍率，必须明确量化策略，避免布局使用原始倍率、光栅化使用另一倍率导致边界漂移。

### 3. 缓存有界性

**P2-1：已有容量机制应直接复用，避免增加永久驻留表。**

| 所有者 | 现有依据 | 修订要求 |
|---|---|---|
| `TerminalFontCache` | `TerminalFontCache.swift:11–12,37–39,50–54,58–72,86–101` | 复用现有 64 个 variant、256 个 identity 上限。将 identity entry 改为持有包装字体，保留 reset |
| `TerminalCoreTextShaper` | `TerminalCoreTextShaper.swift:34–49,134–141` | 保留默认 2048 项 ring 淘汰和 reset |
| Row 缓存 | `TerminalRenderSceneContracts.swift:168–178,383–389` | 保持已有 LRU，验证被淘汰场景能释放包装字体 |
| Atlas | `TerminalGlyphAtlasManager.swift:77–78,153–164,224,310,371–380,419–437` | 字体随成功分配的图集键存活，跟随页面回收、reset、批次和设备作废释放 |

Atlas 的字典实际叫 `cache`。它只在成功打包后插入，空 glyph 不入表，已有页面容量和代际清理机制。因此没有证据表明它会无限累积字体。仍需验证长期缩放后的保留量，尤其是长期未重置的主页面。

删除原来独立的 256 项 `fontCache`，避免两套字体所有者。不要给 Atlas 再加一份脱离页面生命周期的字体注册表。

### 4. 锁纪律

指定三个实现中均未发现显式锁体。

- `TerminalFontCache.swift:6–10,37–39` 明确采用渲染线程所有权。
- `TerminalCoreTextShaper.swift:34–39,83–86` 使用普通可变缓存。
- `TerminalGlyphAtlasManager.swift:65–85,240–247,393–419` 使用普通可变状态及外部 Metal 分配器。

保持各自串行所有权即可，禁止共享可变缓存后补锁。

特别注意，**字典查询也可能隐式调用 `CFEqual`**。预计算 `CFHash` 并不能消除这一点。若未来在锁内查询这种键，仍可能违反锁内零外部 API 调用的纪律。调用方是否持有外层锁，当前白名单无法证明。

---

## Q3 — traits 与 cascade 的兼容性

### 1. 先 traits 再 cascade 是合理顺序，不能直接保证粗体

**P1-2：方案 B 尚缺字重保证。**

`TerminalFontCache.swift:114–129` 的 fallback descriptor 只包含 family 和 size，没有指定 weight 或 symbolic traits。`:133–149` 还包含双 traits 失败后依次尝试 bold、italic、base 的降级逻辑。

顺序反转后，即使成功保留 cascade，也无法仅凭这些 descriptor 证明中文会自动匹配 Semibold 或 Medium。

**反例**：拉丁主字体选中了 Bold，但显式 `PingFang SC` fallback 最终选择 Regular。中文乱码消失，粗体强调却丢失。

建议将构造过程统一为：

```text
resolveBaseFont
    → resolveStyledVariant（保留现有降级顺序）
    → attachCascade（所有返回路径统一经过）
```

如实测 family-only cascade 丢失字重，再由 `TerminalFontCache` 根据实际选中的主字体样式统一构建适配的 fallback descriptor，并验证字体不具备对应字重时的行为。禁止硬编码隐藏 PingFang 字体名称。

**A 必须能够独立修复乱码。** B 属于 fallback 策略调整，不能把它作为 A 正确性的前置条件。即使系统仍返回隐藏字体，A 也必须正确绘制。

### 2. macOS、Nerd Font、Menlo 与 iOS

- `SSHTerminalAppearance.swift:173–185` 表明系统等宽字体只在显式 `sf_mono` 或未找到合适 Nerd Font 时使用。自动模式并非始终使用系统字体。
- `SSHTerminalAppearance.swift:188–200` 将可用 Nerd Font 放在 CJK fallback 之前。B 可能改变 PUA、Powerline、符号字形及中文 fallback 的实际选择。
- `TerminalFontCache.swift:152–176` 使用名称匹配、family 匹配和 fixed-pitch 降级。Menlo、自定义字体同样经过该共享构造流程。
- `TerminalStore+Appearance.swift:155–178` 表明 iOS 的 `auto` 与 `sf_mono` 实际配置为 `Menlo-Regular`，并显式配置 `PingFang SC`、`Apple Symbols`、`Apple Color Emoji`。**A、B 都会影响 iOS**，只是其默认主字体与 macOS 不同。

因此不能按“只影响 macOS 隐藏字体”验收。

### 3. `MacTerminalAppearanceProvider.swift:232`

`MacTerminalAppearanceProvider.swift:17–21,232–251` 通过名称或 family descriptor 解析字体，供 ascent、descent、leading 等度量使用。该处没有构造 cascade，也没有后续 symbolic traits 操作。

**没有发现相同的 cascade 丢失链路，也没有发现拿另一字体的 glyph ID 绘制的行为。**

但它与 `TerminalFontCache.swift:152–176` 存在两份基础字体解析逻辑，可能产生度量和渲染字体不一致。`SSHTerminalAppearance.swift:204–215` 也存在独立的 AppKit 解析路径。

建议作为 **P2-2** 登记并验证。本卡不修改这三个 App 外观文件。若实测发现同一配置下基础字体或度量确实分歧，再由统筹扩大范围，统一解析所有者。

---

## Q4 — 删除完整性与并行派发

### 1. 已确认需要修改的 10 个文件

以下路径以 `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/` 为根。

| 文件 | 精确位置及迁移内容 |
|---|---|
| `Contracts/TerminalRenderSceneContracts.swift` | `:1,9–16,54–64` 改公开 glyph 契约、加入包装类型、更新坐标与倍率说明 |
| `Model/TerminalFontCache.swift` | `:14–18,32–39,58–79,98–101,106–149` 替换 `FontIdentity`、`IdentityEntry`，删除 `scaledPointSizeMilli(for:scale:)`，统一字体驻留与构造 |
| `Model/TerminalCoreTextShaper.swift` | `:7–14,27–32,59–65,99–106,117–125` 删除 run 和缓存键中的 PS 名与重复字号，保留输入和实际 run 字体身份 |
| `Model/TerminalRowShaper.swift` | `:386,421–426,459,476–481` 迁移批量和独立字形两条路径 |
| `Model/TerminalOverlayBuilder.swift` | `:248,256–261,266` 迁移块光标字形与颜色提示 |
| `Model/TerminalIMEGeometryBuilder.swift` | `:372,382–387,392` 迁移预编辑字形与颜色提示 |
| `Metal/TerminalGlyphAtlasManager.swift` | `:60–63,78,245–258,457–469` 删除 `FontCacheKey`、`fontCache`、`resolveCTFont`，接入统一光栅器 |

以下路径以 `Packages/SwiftTerm/Tests/SwiftTermTests/` 为根。

| 测试文件 | 精确位置及迁移内容 |
|---|---|
| `TerminalGraphicsLigaturesAndSearchTests.swift` | `:52–59,71,85` 迁移光栅器调用及两处键构造 |
| `TerminalMetalRendererTests.swift` | `:26–29,42,243` 迁移两处键构造，补真实字体像素校验 |
| `TerminalRowModelTests.swift` | `:98–100,199–206` 迁移模式匹配及字号、倍率断言 |

**还缺第 11 个必改文件：定义 `CoreTextGlyphRasterizer` 的实际源文件。** 其路径不能从本次白名单确定。需要在派发卡中补入该文件，禁止在 Manager 内复制一套光栅器。

另有两个契约注意事项：

- `TerminalRenderSceneContracts.swift:1,9–16` 当前仅导入 Foundation，且枚举为 `public`。包装类型必须满足公开成员的访问级别，并处理 CoreText 条件编译边界。
- 删除的是 glyph 链路中的 `fontPostScriptName` 和重复字号。基础字体配置中的 `postScriptName` 仍承担用户字体选择职责，不应一并删除。

### 2. 与 `TERM-flicker-fix` 的重叠

**已确认上述 10 个文件与用户列出的 `TERM-flicker-fix` 文件集合零重叠。**

`TerminalRenderSceneContracts.swift` 与 `TerminalGPUBackendContracts.swift` 为不同文件。`TerminalRowShaper.swift` 及两个 overlay builder 也不属于所列 viewport、cadence、surface 或 container 文件。

尚未确定光栅器定义文件，因此不能对完整实施集合签发无条件零重叠结论。补齐其路径后再确认即可。公开契约变更按仓库接口归属规则先行。

## 收敛后的必测用例

| 验收项 | 必须证明 |
|---|---|
| 原始 P0 复现 | `HandsOnSignedE` 同场景，中文常规、粗体、斜体、粗斜体均正确，复制内容一致 |
| 字体身份 | 实际隐藏 fallback run 的原始字体与 glyph 配对贯穿整形、缓存和图集，无按名恢复 |
| Retina 几何 | 1x、2x、3x，负 bearing、斜体、组合附标、分数坐标，验证边界、baseline、padding、无裁剪 |
| 彩色字体 | `13pt@2x`、`24pt@2x/3x`，Emoji、肤色、ZWJ、旗帜及 VS16，与原生 CoreText 高分辨率结果对照 |
| fallback 语义 | 系统等宽、Menlo、Nerd Font、自定义字体；真实 run 字重、PUA、连字及中文粗体差异 |
| 缓存反例 | 相同主字体与字号、不同 cascade 顺序；相同像素字号、不同原始字号及倍率；CF 等价对象哈希一致 |
| 生命周期 | 连续缩放、换字体、换主题、混合脚本，覆盖 ring 淘汰、Atlas reset、overflow、设备重建及旧场景释放 |
| 场景一致性 | 普通行、独立 cluster、块光标、IME、DEC 双宽高、平滑滚动、fitBox |
| 工程门禁 | macOS/iOS 构建、真实 Metal 离屏像素对照、TSan、direct/mas 双轨 PASS |

现有 `TerminalMetalRendererTests.swift:73–102` 主要验证输出确定性及部分背景、图像、光标像素。两次稳定地画错同一字形也能通过。新增测试必须验证**目标字形本身**。

**最终派发建议：修订后派发 Neon。** 保留 A 的原始字体身份设计，删除按名重建与重复字号，将设备倍率下沉到唯一光栅器。B 在同一字体构造所有者中独立验证，明确字重验收。补齐光栅器文件和上述两个 P1 的验收条件后，再确认完整文件集合与并行任务零重叠。