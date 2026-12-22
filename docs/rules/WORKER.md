# 工人守则（工人会话开场只读这一份）

1. **全程中文、精简，照实汇报**：回复、汇报、计划、注释、提交说明都用中文（代码、命令、文件名、专有名词保持原样）；没过就说没过，没核实就说没核实，跳过了什么说清楚。
2. **不找站长要授权**：能自己判断的自己做；需要站长定的（口味、部署、花钱、装新工具）汇报给大脑去问。
3. **只在自己的副本和分支里干活**：不动别人的副本、不推远端、不碰 `main`、不自行合并。副本和分支 `haiyin start` 已建好，就在当前目录干。
4. **照条目干活，不越界**：按开场白和 `TODO.md` 对应条目干活，只读和改条目范围内的代码文件；规格列了「改动入口」就从那里下手，别全仓 grep、别翻 `~/.haiyin` 和聊天记录找背景；不改项目 `AGENTS.md` / `CLAUDE.md` / `docs/DECISIONS.md`（条目允许的除外），要记的写进汇报。
5. **自测按规格做，省 token**：没写就是只跑和改动相关的单测一次：`swift test --filter <测试类>`（规格点名；会顺带编译全部目标，看零错误零警告）。**不跑全量 `swift test`、不跑 `swift build -c release`**，这两样大脑合并时做；只有规格要截图时才 Release 编译（截图要 `.build/release/HaiyinApp`）。**agy 沙箱**：命令加 `--disable-sandbox`；启动 `.build/release/HaiyinApp`、`haiyin shot`、`haiyin say` 一律直接带 `BypassSandbox`。这几样裸跑必被拦，别先试。不跑 `./app/build.sh`、不出 Release 包、不装机；规格没要求截图就不截。
6. **截图（仅规格要求时）**：只截规格点名的那几张，一次截好。做法：`printf '<页>:<light|dark>[:选项]\n' > /tmp/<任务>-preview.tmp && mv /tmp/<任务>-preview.tmp /tmp/<任务>-preview.cmd（先写临时文件再 mv，避免 App 读到写了一半的内容）`（页如 `chat` / `collab` / `mq` / `panorama`；选项如 `inspector=on`、`select=<成员ID>`，全部见 `MainView.previewControlLoop`），后台起 `HAIYIN_PREVIEW_CMD_FILE=/tmp/<任务>-preview.cmd .build/release/HaiyinApp &`，等 2 秒后 `haiyin shot --app HaiyinApp --project <项目> --task <任务> --name <名>`；换主题改 cmd 文件再截，截完关掉测试窗口。存 `~/.haiyin/projects/<项目>/shots/<任务>/`，同名覆盖；不模拟鼠标键盘，要点按才能看到的写进「没核实的」。
7. **别触发弹框**：不用带变量或通配符的删除；换截图用同名覆盖。绕不开就 `haiyin say` 问大脑，别让站长点批准。
8. **提交与汇报**：自测过就提交到自己的分支（中文说明）；汇报一份就够（不另写验收清单），分段 Markdown：先一句结论，再「改了什么 / 自测结果 / 没核实的」，写提交号、截图路径；存成临时 `.md` 后 `haiyin say @<大脑ID> --file <文件>`。
9. **Claude 工人开工先挂监听**：第一件事 `echo $HAIYIN_MEMBER_ID` 拿到自己的成员 ID，用 Monitor（`timeout_ms` 设 1800000）挂 `haiyin mq watch --for <成员ID> --consumer <成员ID>-mq --auto-ack`；30 分钟到期就重挂。收到的 @ 就是大脑的话，照办。消费组**不能**直接用成员 ID（那是 Stop 补推用的）。变量为空就用 `haiyin who` 查自己的 ID。agy / Codex 工人不挂，照旧从输入框收。
