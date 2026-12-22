# replaceLeaf 微修 1 窄审（续接）
`App/iOS/Stores/TerminalStore.swift:252` 在 replaceLeaf 成功后加了 `tree.focus(sessionID)`。新增回归 `P2-06A A2-LeftFocus`（`MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift:160–173`），A3 收紧为 split ID 相等。iPad 和 iPhone 均为 47/1，剩下的 1 项是已知的 A7-Ops（B1 回归，另卡处理）。Claude 裁定 APPROVE。只回答有无 P0/P1，3 行以内。
