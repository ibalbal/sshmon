你是 Codex，执行 AirTTY 重构任务 P1-03 的「3a 收尾」。先读：AGENTS.md、docs/refactor/PLAN.md、docs/refactor/cards/P1-03-arch.md（已批准）、docs/refactor/cards/P1-03.progress.md（Claude 的交接，从这里接着做）。

## 范围（只做这些）
1. 把以下 mesh/ptyhost 函数按步骤拆分，每个函数 ≤80 行，纯搬迁、行为不变：
   - process_windows.go StartWithSpec（202 行）
   - pump.go (*Session).runAttachmentPump（132）
   - create.go (*Host).GetOrCreate（99）
   - session.go (*Session).readPTYLoop（85）
   - attach.go (*Session).openAttachment（82）
   参照已拆好的 attach.go / attach_leg.go / attach_input.go、create.go / budget.go 的风格：顶部注释写明步骤，抽出的辅助函数带一行注释。锁的范围和顺序必须与原来一致（`...Locked` 后缀表示调用方持锁）。非测试文件 ≤500 行。
2. 新建 scripts/check-go-file-size.sh：扫描 mesh/ 下所有非 _test.go 文件，超过 500 行即失败；存量超标文件写进 scripts/go-file-size-allowlist.txt（路径 + 当前行数），只允许减少、不允许增加（行数超过 allowlist 记录值也失败）。接入 scripts/test-all.sh 的门禁段。
3. 更新 docs/refactor/cards/P1-03-arch.md §3 的文件表，与 P1-03.progress.md 中的实际文件表一致（含 attach_leg.go、attach_input.go、stream.go、testhooks.go、internal/testkit、internal/winshell）。

## 禁止
- 不改任何测试断言；不新增或改变公共 API（导出名）；不碰 App/**、Packages/**、netd 以外的业务逻辑。
- 不做 3b 及以后（connsvc 等）的任何工作。
- 不修改系统网络配置；不上传任何东西；不 commit、不 push、不建分支（用户会统一提交）。
- 范围外发现的问题写进 docs/refactor/BACKLOG.md，不要动手修。

## 环境（在 mesh/ 下运行 Go）
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off

## 验收（全部要过，输出摘要写进结果文件）
cd mesh && gofmt -l frame ptyhost internal netd mobile   # 必须为空
go vet ./... && GOOS=windows go vet ./ptyhost ./netd ./internal/... && GOOS=linux go vet ./ptyhost ./netd
go test -race -count=1 ./frame/... ./ptyhost/... ./internal/... ./netd/... ./mobile/...
./scripts/check-go-file-size.sh（在仓库根运行）
另：用脚本确认 ptyhost 中非测试函数没有超过 80 行的。
已知且不属于本任务：GOOS=windows go vet ./mobile 失败（SFTPOpenRequest 只定义在 unix 文件里）；server/relay.go、server/udp_relay.go 未经 gofmt。

## 交付
在 docs/refactor/cards/P1-03.progress.md 末尾追加「3a 收尾（Codex）」一节：改了哪些文件、各函数拆分前后的行数、测试命令与输出摘要、未完成项。race 测试日志写到 docs/refactor/phase-1-evidence/p1-03a-finish-race.log。
