# 海印待办

规矩见 `AGENTS.md`、`docs/rules/WORKER.md`。**每个任务的规格单独一个文件 `docs/tasks/<编号>.md`，工人只读自己那份**；本表只留进行中和待办，合并后只把这一行挪进 `docs/TODO-归档-20261214.md`，规格文件永久留在 `docs/tasks/` 备查。

## 任务表

| 编号 | 内容 | 谁做 | 状态 |
|---|---|---|---|
| T241 | 修复 agy 启动资格校验失败（Account ineligible 等）被海印漏报、误判送达与卡死在未接入/idle | agy | 进行中 |
| T240 | CLI 模型与思考强度（Thinking effort）二级选择器（agy / Claude Code 直聊页、新建会话与卡片弹窗 + `--model`/`--effort` 全链路透传） | agy | 待办（等 T241 修完后换号重派） |
