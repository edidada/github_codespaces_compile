# ts/agnes_harness/linux/latest

Agnes Harness（[AgnesAI-Labs/agnes-harness](https://github.com/AgnesAI-Labs/agnes-harness)，AGH 智能体框架）Linux x86_64 源码构建。

- 工具链：Node.js 24.20.0、pnpm 10.34.5
- 构建：`AGNES_NATIVE_BUILDER=glibc228` 构建原生模块 + `@agnes/cli build:local`
- 产物：`_agnes_harness_build/artifacts/agnes-harness-linux-x64.tar.gz`（完整本地发行版）+ `VERSION.txt` / `COMMIT.txt` / `BUILD-INFO.txt`
