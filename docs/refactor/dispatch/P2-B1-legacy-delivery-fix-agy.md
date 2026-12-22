## B1 回归 · 旧平台控制器的指定会话投递被准入拒绝（agy，单进程）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 主仓库。所有测试在前台运行，命令加 `timeout 900`。不要执行 kill / pkill，不读 `.git`，不运行 git。

## 现象（Claude 二分确认）
iOS 功能套件 `P2-06A A7-Ops`（`App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift:468`）报 `Diff delivery mismatch: sent=0`。
- 在 06B 分支合并主线之前的 `22acfb5` 上：47/0 通过。
- 合并之后的 `fa1643a` / `65a7b3a` 和当前主线上：46/1 失败。
- 这次合并没有改动 App/iOS，只带进了 B1（`1e7058d`，写入准入重写）和 B2a。
- 嫌疑：旧控制器 `MobileTerminalSessionController.writeReviewInput`（`:400`）调用 `TerminalSessionInputAdmission.admit(data, forSessionID:)`（`TerminalPTYTransport.swift:27–45`，kind 为 `.reply(generation: nil)`），在 B1 的新准入下返回 nil 或 false。macOS `TerminalConnectionDriver.swift:16` 走同一个准入，可能有同样的问题。

## 要求
1. 定位根因：写明是 `captureParsed` 拒绝、`immediateSessionID` 不符，还是旧控制器没有把 B1 需要的事件交给 `observe`；给出文件和行号。
2. 按所有权修：
   - 如果 B1 的准入语义对「指定会话投递」本身就错了，在 SSHMonCore 准入的所有者处修，同时保证 B1 的全部测试仍然通过；
   - 如果是旧控制器没把事件交给准入，在控制器那一处补齐事件转交，不要在调用点绕过准入。
   - 无论哪种，**不得为测试开特例，不得跳过准入**。
3. macOS：用同一路径的现有测试确认是否受影响。没有对应测试就补一个：Diff 投递只写入指定会话。
4. 验证：
   - iOS 在 iPad 和 iPhone 上跑 `--run-ios-unit-tests`，安装与启动方法见 `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md` §3，要求 47/0 以上；
   - SSHMonKit 全量；
   - macOS App 相关测试。
5. 报告写入 `docs/refactor/phase-2-evidence/p2-b1-legacy-delivery.md` 后停止。
