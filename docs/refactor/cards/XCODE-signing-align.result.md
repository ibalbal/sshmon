# XCODE-signing-align 交付结果

## 0. 方案说明
严格执行 `XCODE-signing-align` 目标及统筹 `#132` 简洁架构裁定：
- **目标**：(1) 在 `SSHMon.xcodeproj/project.pbxproj` 直接管理 `DEVELOPMENT_TEAM = KFP79FTT2F`（克隆后无需 `Config/Local.xcconfig` 即可在 Xcode 开箱签名构建）；(2) 在 Xcode `Signing & Capabilities` 自由增删 Direct/MAS/Widget/iOS 能力（`App Groups`、`iCloud`、`APNs`、`Associated Domains`），不破坏 Direct 非沙盒与 MAS/Widget 沙盒不变量。
- **架构收敛**：`scripts/sync-signing-config.py` 收口至 **377 行**（`<= 380` 行上限），以仓库内真实 `Config/*.entitlements` plist 为唯一真源；不重造 CMS/DER/Apple CA 密码学验签或生成文件锁（由 macOS `xcodebuild` / `codesign` / AMFI 原生负责）。

## 1. 改动文件清单（严格限定在归属文件内）
- `SSHMon.xcodeproj/project.pbxproj`：6 个原生目标（`SSHMonApp`、`SSHMonAskpass`、`SSHMonWidget`、`SSHMonAppTests`、`SSHMonIOS`、`SSHMonIOSWidget`）× Debug/Release 共 12 个配置按 Xcode 原生格式设置 `DEVELOPMENT_TEAM = KFP79FTT2F;`。
- `Config/Base.xcconfig`：移除空白 `DEVELOPMENT_TEAM =`，补充注释说明由 `project.pbxproj` 目标级配置驱动。
- `Config/Local.xcconfig.example`、`Config/README.md`：更新 Xcode 原生 Team & Capabilities 工作流、`DEVELOPMENT_TEAM` 解析优先级与 CLI 打包说明。
- `scripts/sync-signing-config.py`（377 行）：删除硬编码 `MACOS_MAS_ENTITLEMENTS` 及硬编码 iOS 重建字典；直接读取受控 `Config/*.entitlements`；无本地覆盖时不生成 `.build/XcodeConfig/*.entitlements` 且保持 `SSHMON_APP_ENTITLEMENTS` 指向受控 `Config/macOS*.entitlements`；有本地覆盖时增量合并/剔除并保留全部自定义能力；统一 `DEVELOPMENT_TEAM` 解析（`CLI --team > env > Local.xcconfig > project.pbxproj > Base.xcconfig`，`--xcode-preaction` 尊重 Xcode 传入值）；为 App 与 Widget 分别按目标展开宏并统一显式共享组解析与双目标渲染来源。
- `scripts/check-apple-standards.sh`：将 Direct `direct_ent != {}` 替换为禁止 `com.apple.security.app-sandbox`；保留 MAS/Widget `app-sandbox == True`；移除已删 `MACOS_MAS_ENTITLEMENTS` 漂移检查；接入 `scripts/test-signing-config.py`。
- `scripts/lib/dual-track.sh`：新增 `sshmon_read_team_id`；恢复 `sshmon_normalize_track_name` 大小写无关（`tr '[:upper:]' '[:lower:]'`）；`sshmon_verify_bundle_track` 新增 `--team` 原生 `codesign -dvv` `TeamIdentifier` 校验、修复 `find` 吞错、全部内嵌命令带 `|| return 1`，并对 MAS `com.apple.security.app-sandbox` 与必选沙盒键执行严格布尔 `is True` 检查。
- `scripts/build-app.sh`：接入 `--team`、`sshmon_read_team_id` 回退（不跨团队静默选错证书，非 ad-hoc 时向最终验签传递 `--team`）；Direct 轨道只要渲染后的 entitlements 非空即传 `--entitlements`（即使 `has_valid_app_group == 0`）；保留 `Contents/embedded.provisionprofile`；安全校验 `--output`（拒绝空值、非 `<Name>.app`、符号链接、非 AirTTY 目录及 `find` 失败/纯换行文件名目录）并使用独立同级 `.airtty-backup.*` 安全发布（无 `previous.app` 碰撞，发布/回滚失败保留旧产物）。
- `scripts/test-signing-config.py`（新增）：自包含确定性测试套件，覆盖 Team 回退与优先级、Direct/MAS/iOS 能力保留、双目标宏展开与共享组一致性、沙盒不变量、`build-app.sh` Direct 非空能力/embedded profile 保留/安全输出校验、以及仓库 12 配置矩阵。
- `docs/refactor/dispatch/XCODE-signing-align-review-codex.last.md`：Codex 6.3 只读对抗审查最终 `APPROVE (0/0/0)` 结论。

> 未改动基线 `Config/macOS.entitlements`、`Config/macOS-MAS.entitlements`、`Config/macOSWidget.entitlements`、`Config/iOS.entitlements`、`Config/iOSWidget.entitlements`（保持干净基线）。

## 2. 删除符号与零命中验证
- 已删除 `MACOS_MAS_ENTITLEMENTS` 字典与硬编码 iOS entitlement 重建字典。
- 验证命令：`/usr/bin/grep -rn "MACOS_MAS_ENTITLEMENTS" scripts/ Config/ SSHMon.xcodeproj/`
- 结果：仅命中 `scripts/test-signing-config.py` 中否定断言 `self.assertFalse(hasattr(self.mod, "MACOS_MAS_ENTITLEMENTS"))`，生产代码与配置 **0 命中**。

## 3. 测试与构建验证（RED → GREEN）
- **RED（基线 `c6db4e22`）**：初版测试针对旧 `sync-signing-config.py` 运行失败 8/9（无 `Local.xcconfig` 无法解析 `pbxproj` Team、Direct 能力被抹除、MAS 能力被 `MACOS_MAS_ENTITLEMENTS` 覆盖、iOS 禁用项重建抹除自定义能力等）。
- **GREEN（最终代码）**：
  1. `python3 -B scripts/test-signing-config.py -v`：**Ran 5 tests — OK**（`sync-signing-config.py` = 377 行 `<= 380`）。
  2. `bash -n scripts/build-app.sh scripts/lib/dual-track.sh scripts/check-apple-standards.sh`：exit 0。
  3. `./scripts/check-apple-standards.sh`（Direct）& `./scripts/check-apple-standards.sh --track mas`（MAS）：均 **PASS**。
  4. `./scripts/test-all.sh --only standards`：**verdict PARTIAL, exit 0**（`apple-standards PASS`、`data-isolation PASS`、`unwired-hooks PASS`、`go-file-size PASS`），summary 路径：`.build/test-all/20261226-190511-1457/summary.txt`。
  5. 无界面 Xcode 与本地打包验证（Direct & MAS，`Config/Local.xcconfig` 缺失与存在）：
     - `CODE_SIGNING_ALLOWED=NO bash scripts/build-xcode.sh`（Direct，`Local.xcconfig` 缺失）→ **BUILD SUCCEEDED**
     - `CODE_SIGNING_ALLOWED=NO bash scripts/build-xcode.sh --track mas`（MAS，`Local.xcconfig` 缺失）→ **BUILD SUCCEEDED**
     - `CODE_SIGNING_ALLOWED=NO bash scripts/build-xcode.sh`（Direct，`Local.xcconfig` 存在）→ **BUILD SUCCEEDED**
     - `CODESIGN_IDENTITY=- bash scripts/build-app.sh --track direct --output /tmp/.../Direct.app` → **PASS**
     - `CODESIGN_IDENTITY=- bash scripts/build-app.sh --track mas --output /tmp/.../MAS.app` → **PASS**

## 4. Codex 同等标准对抗审查
- 命令：`/opt/homebrew/bin/codex exec -m gpt-6.3-astra -c model_reasoning_effort=high -s read-only -o docs/refactor/dispatch/XCODE-signing-align-review-codex.last.md ...`（逐字包含 `请少用点额度，输出、思考和质量不变。`；仅入库 `.last.md`，无原始 stdout 日志）。
- 结论：**`VERDICT: APPROVE (0/0/0)`**（见 `docs/refactor/dispatch/XCODE-signing-align-review-codex.last.md`）。

## 5. `AGY-CODE-RULES.md` §2 零补丁自查
- **绕过所有权**：未引入单例/全局注册表/反射/swizzle；`Config/*.entitlements` 为唯一权限真源，`sync-signing-config.py` 为唯一 Team/共享组/宏展开解析器。
- **豁免与特例**：无测试专用生产分支或环境变量开关。
- **事后对账 / 新旧并存**：已彻底删除 `MACOS_MAS_ENTITLEMENTS` 与硬编码 iOS 重建字典，无新旧并存或过渡开关。
- **吞错**：已清除 `ls -A 2>/dev/null`、`find ... || true`、`PlistBuddy ... || true` 等吞错模式，失败均显式返回非零。
- **测试补丁**：无 `sleep`/`Task.yield`，全部在临时目录执行真实脚本与真实 `/usr/bin/codesign`。

## 6. 未完成项 / 验证边界
- 未执行 macOS GUI `xcodebuild test`（按约定避让用户实机测试）与真实 Apple Developer ID 归档/公证上传（需用户真实账号与钥匙串证书在桌面环境操作）。
