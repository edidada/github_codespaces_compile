# ts/agh_app_posttrain/linux/latest

AGH 后训练工作台插件（[AgnesAI-Labs/agh-app-posttrain](https://github.com/AgnesAI-Labs/agh-app-posttrain)）Linux x86_64 源码构建。

- 工具链：Node.js 24.20.0、pnpm 10.34.5
- 依赖 SDK：agnes-harness 固定提交（从插件 `.github/workflows/verify-plugin.yml` 解析）
- 构建：SDK 预览声明 + 原生辅助 → 插件 `typecheck` / `build` / `test` / `check:package`
- 产物：`_agh_app_posttrain_build/artifacts/agh-posttrain-plugin-<version>.tgz` + `package-receipt.json` / `VERSION.txt` / `COMMIT.txt` / `BUILD-INFO.txt`
