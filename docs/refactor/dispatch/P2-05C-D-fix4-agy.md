# P2-05C-D fix4 · 删除旧投递路径 + 独立会话复用（agy，小卡）

先完整读 `docs/refactor/cards/AGY-CODE-RULES.md`，全程遵守。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-05c-d`，在现有未提交的 diff 上继续改。
- 不要运行 git，也不要读 `.git`。禁止大文件上传或下载。

## 1. 删除旧的 `sendToTerminal` 路径（新旧并存，属于补丁写法）
- `DiffReviewStore.swift:39`、`SourceControlStore.swift:39`：删除 `sendToTerminal` 属性，以及 `:331/:359`、`:369/:391` 中的 `else if let sendToTerminal` 分支和相关守卫。投递只保留 `sendToBoundTarget` 加上绑定目标这一条路径。
- 生产代码和测试里所有给 `sendToTerminal` 赋值的地方，一并改为新路径。
- 按钮可用性：`DiffReviewView.swift:146`、`ChecksPanelView.swift:82` 不再判断 `sendToTerminal == nil`，改为判断 store 是否已接好 `sendToBoundTarget` / `captureActiveWriteTarget`。是否有可投递的终端，在点击时判断；点击时没有目标，就就地提示「没有可投递的终端。」，不要预先把按钮置灰。

## 2. 点击时同步绑定目标
- 在 `DiffReviewView.swift:133`、`ChecksPanelView.swift:70` 的按钮 action 里，先**同步**调用 `captureActiveWriteTarget` 拿到 `TerminalWriteTarget`，再开 `Task`，并把这个目标传进 store 的发送方法，例如 `sendOpenNotesToAgent(boundTarget:)`。
- store 内部不再自己捕获目标。删掉「boundTarget 为 nil 时由 store 自行捕获」的分支，让 boundTarget 成为必传参数。
- 其他把目标放到 `Task` 里异步捕获的入口（AIOps、Bot 等）按同样方式处理。报告里列出所有入口。

## 3. 打开普通远端终端时，不复用 Bot 占用的会话
- `WorkbenchCommandRouter.swift:104–115`：`createNewTab == false` 时调用的 `model.terminalSession(for: hostID)` 可能返回属于 Bot 的会话。改为：只在「独立会话」里挑选，复用 `WorkbenchStageResolution` 中同一个 `isStandaloneSession` 判断；挑不到就新建。
- 检查 `terminalSession(for:)` 的其他调用方。凡是用于「作为独立终端显示」的地方，都使用同一个判断。

## 测试（先 RED，后 GREEN）
- 生产接线下，Diff 的「发送」按钮可用；点击后，内容送到点击时显示的那个终端。
- 点击后、Task 执行前切换舞台：内容仍然送到点击时的终端；如果那个目标已经变化，则拒绝投递。
- 某主机只有被 Bot 占用的会话时，经命令路由打开普通终端：结果是新建一个独立会话，舞台不为空。

## 验收
- 双轨门禁都要 PASS：用 `caffeinate -u -d -i` 包住 `./scripts/test-all.sh --track direct` 和 `--track mas`。
- 长时间运行时用 `sleep 60` 循环等待。一次只执行一条简单命令，不要用管道、`&&` 或 `;`，输出写到 `.build/` 下的文件里。
- 在 `p2-05c-d.md` 末尾追加「fix4」一节，写明：改了哪些文件、删了哪些符号、目标捕获入口清单、RED/GREEN 记录、门禁路径。
