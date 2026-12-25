# 海印待办

规矩见 `AGENTS.md`、`docs/rules/WORKER.md`。**每个任务的规格单独一个文件 `docs/tasks/<编号>.md`，工人只读自己那份**；本表只留进行中和待办，合并后只把这一行挪进 `docs/TODO-归档-20261214.md`，规格文件永久留在 `docs/tasks/` 备查。

## 任务表

| 编号 | 内容 | 谁做 | 状态 |
|---|---|---|---|
| T220 | Mac 后台 PTY 托管底座（POSIX PTY + `haiyin host` 独立守护进程 + 统一路由） | agy | 进行中 |
| T221 | CLI 与收件接入后台 PTY（`haiyin start` / `inbox` / 离线自动恢复） | agy | 待开始（依赖 T220） |
| T222 | App 默认无终端后台 PTY 托管 + 顶栏「打断 / 关闭 / 在终端打开」与权限页降级 | agy | 待开始（依赖 T220） |
