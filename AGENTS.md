# XPin 分支与发布约定

- 日常开发、修复、测试和本机安装使用 `dev`。先检查工作区和分支，保留其他任务的修改，切换前处理好未提交的代码。
- 完成并验证改动后，将相关提交同步到 GitHub 的 `origin/dev` 和 Gitee 的 `gitee/dev`。只提交本次开发需要的文件，排除本地日志、实测数据、密钥和构建产物。可以用 `git xpin sync` 同步三个干净的开发分支。
- 安装一款开发版用 `./scripts/build-app.sh --sync-dev`（在对应客户端仓库执行）。公共库变更后，在三个仓库都处于 `dev` 时用 `git xpin install` 更新两款应用。
- 只有用户明确要求正式发布时，才允许合并到 `main`、推送正式分支、打正式标签或创建 Release。查看或切换到 `main` 不代表授权发布。正式发布结束后回到 `dev`。
- 三个同级仓库为 XPinCore、XPinPerfTest 和 XPinChargeTest。首次使用快捷命令或更新命令本身时，在 XPinCore 的 `dev` 运行 `./xpin.sh setup`，仅配置这三个本地仓库。详见 XPinCore 的 README。
