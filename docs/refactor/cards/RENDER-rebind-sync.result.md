# RENDER-rebind-sync · 已实现，待审查

连续绑定在渲染线程分两次接收时会丢失背景帧，第一次绑定还没提交 GPU 就能复现。
原猜测中「第一帧可能已作废」成立，GPU 完成时间和看门狗不是触发条件。三条确定性用例均已先红后绿。
保留现有呈现需求和绑定来源记录，删除独立的完整帧、清屏标志。复制通过校验后才替换上一帧，代价是复制期间短暂保留一个 Swift 值，行和图像沿用写时复制。

## 证据

- 原用例 `TerminalRenderIsolationRealMetalTests.swift:350–385` 在第 35、70 步同时启用同步输出和双绑定，等的是目标会话 GPU 完成回调。跨会话且 DEC 2026 还未给出完整内容时，要求目标背景色、零行、零旧会话像素，结束同步才显示新内容。
- 两次绑定都在邮箱被取走之前到达时，`pendingCrossSessionTransition` 保留 A → B 的信息。若中间已取走第一次绑定，`TerminalRenderSurfaceMailbox.swift:145–147` 清除此标记，下一次正确分类为 B → B。旧 `TerminalRenderSurfaceTypes.swift:350–353` 却无条件取消清屏。此时还没有 B 的完整帧，`TerminalRenderSource.swift:249–252` 遇到同步输出直接返回 false。旧 `:274–276` 虽有新版本需求，却因两标志都为 false 排除了工作，场景解析也没有可提交的帧。
- `TerminalSessionIsolationTests.swift:76,83` 使用真实解析器、假时钟和可控 GPU。第一条在两次绑定间只取走控制消息，确认 GPU 仅收过 A。第二条让 B 首帧在途，直到新绑定提交后才释放旧回执。两条旧代码均在首个节拍失败，报 `Latest binding must present B's background without another output event`。这证明无需看门狗到期即可丢帧，历史门禁没有逐帧记录，无法断定当次具体落入哪个窗口。
- 同会话已经有完整帧时还有一个窗口。第二次绑定在复制中到达，旧逻辑连上次校验通过的帧一起清空。新增 `TerminalSessionIsolationTests.swift:155` 在复制返回前重绑，修复前画面快照仍为第 1 代，当前已到第 3 代。修复后第 3 代重画完整内容，未显示同步中的 PARTIAL。

## 变更清单

以下生产文件在 `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Scheduling/`。

- `TerminalRenderSurfaceTypes.swift:258–263,301–336` 所有绑定都使用最后一次指定的背景色并推进呈现版本。绑定有效且需求就绪即有工作。会话切换清空旧内容，同会话保留完整帧来源。
- `TerminalSessionIsolation.swift:65–73,117–130` 在临时帧上复制，验证权限与代际后才交给渲染线程。过期候选帧直接丢弃。绑定跟踪器负责跨会话清除来源。
- `TerminalRenderSurface.swift:372–378,412–418` 仅处理有效复制，按提交帧上下文判断有效内容变化。
- `TerminalSurfaceSubmitter.swift:188–202,318–332` 完整帧来源存在时重画该帧，否则提交目标背景。清屏标识、输入延迟归属和快照发布共用捕获上下文，背景不发布文本快照。
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalSessionIsolationTests.swift` 新增上述三条，覆盖无新输出、迟到回执、空闲无定时器和无额外提交、解冻、保留同会话完整内容。`MacTerminalSurfaceHostTests.swift:239` 删除双绑定时跳过提交断言的豁免。原真实 Metal 用例未改。
- `TerminalPresentationDemand` 仍独占版本与交付状态，`TerminalFrameScheduler` 未改。没有增加重试、延长超时或等待。

删除下列字段、参数和方法，SwiftTerm 源码与测试检索为零命中。

```sh
rg -n 'hasCompleteFrame|isClearingForSessionSwitch|resetForCrossSession|resetAfterInvalidatedCopy' Packages/SwiftTerm/{Sources,Tests}
```

## 验证

日志均在本工作区 `.build/rebind/`。首次 Metal 编译用 /var 路径失败，改用安装组件对应的 /private/var 绝对路径后正常。每次测试设置独立数据根，未运行全量门禁。

```sh
export TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"
export EXTERNAL_TOOLCHAINS_DIR="$(echo /private/var/run/com.apple.security.cryptexd/mnt/*MetalToolchain*)"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/spm-module-cache" SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/spm-module-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH" .build/rebind
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm -j 4 --filter 'TerminalSessionIsolationTests/testDEC2026Rebind'
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm -j 4 --filter 'Render|Scheduler|Occlusion|Surface|Diagnostics|TerminalSessionIsolationTests'
```

| 日志 | 结果 |
| --- | --- |
| red.log → green.log | 首两条均在第 124 行失败 → 2/2 通过。随后补充了解冻后再次绑定的内容断言 |
| midcopy-red.log → midcopy-green.log | 复制中重绑第 191 行报 1 != 3 → 3/3 通过 |
| scope-final.log | 154 条，149 通过，5 条可选 Release 基准跳过，0 失败，13.530 秒。原 Metal 100 次迁移、静态和隐藏空闲零提交、HUD、迟到回执、慢 GPU 丢回执、B6 看门狗及撤权隔离均通过 |
| stress-final.log | 最终代码单进程串行 20/20，0 跳过，0 失败，32.666 秒。总计 2,000 次切换，零错误会话像素。日志末尾确认 6 个压力进程均已停止并回收 |

### CPU 压力复现

在 SwiftTerm 测试目录临时创建 `TerminalRebindStressRuns.swift`，仅含 `import XCTest` 和原测试类的扩展。扩展内 01 至 20 各一个方法，形式为 `func testRebindStress01() throws { try testRealMetal100CrossSessionMigrationsAndWindowMovesZeroWrongSessionPixels() }`。每次都直接调用原方法，未改原断言或超时。以下命令在独立 zsh 子 shell 内运行，沿用上述环境。压力完成已删除临时文件，再跑最终定向集。

```zsh
set -eu
pids=()
cleanup() {
  for child in "${pids[@]}"; do kill "$child" 2>/dev/null || true; done
  for child in "${pids[@]}"; do wait "$child" 2>/dev/null || true; done
  echo "Stopped and reaped ${#pids[@]} workers."
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
for n in 1 2 3 4 5 6; do /usr/bin/yes >/dev/null & pids+=($!); done
echo "CPU workers ${pids[*]}"
swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/spm-swiftterm -j 4 --filter 'TerminalRenderIsolationRealMetalTests/testRebindStress'
```

### 四项检查

`checks-final.log` 记录 Apple 标准 direct 通过，29 条提示（原有行数 28 条及跳过跟踪文件扫描 1 条）。按禁用 Git 的要求，只在内存中让脚本跳过第 6 项的跟踪文件查询，另用 rg 扫描工作区可见文件，IP 模式零命中。此范围不等同于 Git 跟踪集，脚本文件未改。数据隔离通过，接线检查通过（135 个，123 已接线，12 个既有豁免），Go 行数通过（394 个文件，69 个既有例外）。

```sh
set -eo pipefail
export TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"
export PYTHONDONTWRITEBYTECODE=1
sed -e 's/^ROOT=.*/ROOT="$PWD"/' -e '292s/.*/if false; then/' -e '310s/Not inside a git worktree/Git disabled by request/' scripts/check-apple-standards.sh | bash -s -- --track direct
if rg --no-config --no-require-git -l -g '!scripts/check-apple-standards.sh' -g '!*.p12' -g '!*.pem' -g '!*.key' -g '!*.mobileprovision' -g '!*.local.*' '139\.224\.[0-9]+\.[0-9]+|139, *224, *[0-9]+, *[0-9]+' .; then exit 1; else [[ $? == 1 ]] && echo 'No exposed IP matches (workspace scope)'; fi
bash scripts/check-data-isolation.sh
bash scripts/check-unwired-hooks.sh
bash scripts/check-go-file-size.sh
```

## 自查与未完成项

- 所有权无旁路，无关联对象、单例、全局表、反射。无场景布尔开关、环境或测试专用生产分支。无 didSet 对账，未引入可选依赖回退或新旧路径。
- 无 try?、空 catch 或吞错。无新增暂态标志，候选只在复制调用期间存在。未增加 sleep、yield、等待、重试或放宽断言。新增或修改锁体为零。改动 Swift 文件均不超过 500 行。
- 无待裁定接口和本卡遗留实现。未运行 Git，未改 SSHMonKit、App 或 mesh。按派发范围仅作定向验证，未做双轨全量验收。
