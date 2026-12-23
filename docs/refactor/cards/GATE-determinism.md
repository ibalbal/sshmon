# GATE-determinism · 门禁只有确定性的通过和失败（Claude 2026-12-23）

## 终点线
同一份代码连续跑全量门禁，结论必须稳定。只要有用例失败，就说明产品或测试里有真实缺陷；不能出现「重跑一次就过」。

## 现场（BACKLOG「门禁偶发失败」，同一族问题已出现 3 次）
- `AirTTYNetdKillTests.testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce`：「leader cancellation reaches both followers」在 3 秒时超时，当时机器负载很高（direct 20261223-163450-4557）。
- `AirTTYLocalPTYLaunchTypesTests.testPlainShellUnconfirmedExitDoesNotReturnForgottenWithoutCheckpointing`：脚本 EOF 和 `forget(.terminating)` 发生竞态，结果在 `daemonUnavailable` 和 `nil` 之间不确定（direct 20261223-165120-41247）。
- `P209ProviderLifetimeTests.testMonitorUntilClose`：脚本 socket 返回 `unavailable` 后抛出 CancellationError（mas 20261223-171732-92416）。

## 设计
1. **先定产品语义**：遇到「谁先发生不确定」的情况（例如 EOF 和关闭判定），先确定产品上应该给出什么结果，由所有者统一给出，测试只断言这个语义。不要让测试去适应偶然的执行顺序。
2. **等待改成等事件**：全面盘点 SSHMonKit、SwiftTerm 和 App 测试中按时长等待的写法，包括固定秒数的 `waitForCondition`、`AirTTYTestWait`、`Task.sleep` 和 `asyncAfter`。能等所有者发出的事件、能用受控时钟的，一律改掉。确实要等外部真实进程的，超时要按「最坏负载」来设，并在超时信息里输出诊断状态。
3. **门禁诊断**：任何用例失败时，test-all 自动把失败的用例单独重跑 3 次，把结果写进 summary（「单独重跑 3/3 失败」或「单独重跑 0/3 失败」）。这只用于定位问题，**不改变结论**：结论照样是 FAIL。

## 验收
- 三个已知偶发失败的用例：根因写清楚，由所有者修正。修好后，在高负载下（同时跑一份 `swift test`）单独连跑 20 次，全部通过。
- 盘点清单和改动清单写进结果文件，保留的时长等待逐条说明理由。
- 门禁诊断功能自身要有测试，或者有可以复现的演示日志。

## 范围
测试和 test-all 脚本，以及为确定语义而需要修改的所有者代码。**不要**改 DATA-isolation 和 MAC-parity 正在改的生产文件（AppModel*、*Store、LocalPTYSession*、Workbench 分屏、搜索相关的文件）；确实需要改时，先停下来在结果文件里说明。
