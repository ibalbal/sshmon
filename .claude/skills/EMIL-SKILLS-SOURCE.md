# emil-* skills 来源

- 来源：https://github.com/emilkowalski/skills（MIT，见 `EMIL-SKILLS-LICENSE`），2026-12-22 下载时 HEAD 推送时间为 2026-12-17。
- 安装了 9 个和原生 App 相关的 skill，加 `emil-` 前缀，避免与 `apple-design`（dickwu/apple-design-skill）同名冲突。只改了 `name:` 一行，正文未改。
- 未安装纯网页的 skill：animate、animate-expo、animation-performance、mobile-native、fix-layout-shift、ask-sonner、pick-ui-library、prototype、ui-research、emil-design-eng、find-animation-opportunities、improve-animations、learn-taste、ask-emil。

## 分工（Claude 2026-12-22）
- `apple-design`（dickwu）：静态 HIG 审查关，五个维度，Critical / High = 0。
- `emil-*`：交互与动效（即时反馈、手势跟随、弹簧、速度衔接、惯性、打断、转场、减少动态效果）。
- 两者原理一致。emil 的示例是网页写法（CSS / Pointer Events / Motion），落到本项目时一律翻译为原生 API，并以 `docs/refactor/design/interaction-motion.md` 为准。
- 与本项目原则冲突时以本项目为准：终端内容实色，不用半透明；键盘操作不加动画；用户裁定 D 的结束进程确认保留。
