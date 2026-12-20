# llm/qwen4/linux/latest — Qwen4-35B-A3B BF16 部署与 OpenCode 测试脚本

对应软件：`Qwen/Qwen4-35B-A3B` 官方 BF16 权重（55 个文件，约 105.87 GiB），vLLM nightly `0.36.0rc1.dev411+g0de17f47d`，transformers `5.26.0`，OpenCode `v2.6.4`。
默认部署环境：AutoDL RTX PRO 6000 96GB（Linux x86_64，root 用户，工作目录 `/root`）。

## 脚本清单

| 脚本 | 作用 |
|---|---|
| `install_vllm.sh` | 创建 `/root/qwen-env`（Python 3.12），下载并 SHA-256 校验固定版本 nightly wheel（240,064,806 字节），安装 vLLM `0.36.0rc1.dev411+g0de17f47d`、`transformers==5.26.0`、`flashinfer-python==0.7.7` 等并校验 |
| `get_model_qwen4.sh` | 从 `hf-mirror.com` 获取 Qwen4-35B-A3B 文件清单，20 路并行、`curl -C -` 断点续传下载到 `/root/autodl-tmp/models/Qwen4-35B-A3B`；worker 无 `--retry`/`--max-time 14400`，外层最多重试 50 次，完成后逐文件校验大小 |
| `verify_model.sh` | 调 HF API 获取 `lfs.sha256`/文件大小，逐文件 SHA-256 校验（无 sha 的文件做大小校验），日志写入 `/root/autodl-tmp/qwen4_hash_verify.log` |
| `install_opencode.sh` | 下载并 SHA-256 校验 Node.js `v22.23.5` 和 OpenCode `v2.6.4`（npmmirror + gh-proxy） |
| `launch_vllm.sh` | 生成 `/root/.config/qwen4_api_key`（600），以 `MAX_JOBS=8`、`--max-num-seqs 64` 等参数启动 vLLM（`qwen4-35b-a3b`，127.0.0.1:8000）并等待 `/health` 200 |
| `test_api.sh` | 校验 `/v1/models` 鉴权、非流式/默认 thinking（`message.reasoning`）/流式/代码生成/Tool Calling/OpenAI SDK |
| `test_opencode.sh` | 必要时向 `/root/miniconda3/bin/python` 安装 fastapi/uvicorn/pytest/httpx；写入 `/root/.config/opencode/opencode.json`（上下文 1048576）并运行 FastAPI Todo CRUD 自动编码 + pytest 任务 |
| `install_sglang.sh` | 创建独立 `/root/sglang-env`（Python 3.12），安装 `sglang==1.0.1` 和 `openai` 并校验版本/GPU（不影响 `/root/qwen-env` 的 vLLM 环境）；`CHECK_ONLY=1` 仅校验 PyPI 元数据 |
| `launch_sglang.sh` | 启动 SGLang 服务（`qwen4-35b-a3b`，127.0.0.1:30000，BF16，官方 RTX PRO 6000 BF16 + NEXTN/MTP 配方，`--max-running-requests 48`），复用 `/root/.config/qwen4_api_key` 并等待 `/health` 200；`PRINT_ONLY=1` 只打印启动命令 |
| `test_sglang_api.sh` | 复用 `test_api.sh`，默认指向 `http://127.0.0.1:30000/v1` |
| `test_sglang_opencode.sh` | 复用 `test_opencode.sh`，默认指向 SGLang 30000 端口 |

## 推荐执行顺序

```bash
cd llm/qwen4/linux/latest
bash install_vllm.sh
bash get_model_qwen4.sh
bash verify_model.sh
bash install_opencode.sh
bash launch_vllm.sh
bash test_api.sh
bash test_opencode.sh
```

常用环境变量：`PARALLEL=20`、`WORK_DIR`、`DEST`、`HF_ENDPOINT`、`MAX_JOBS=8`、`READY_TIMEOUT=3600`、`OC_TIMEOUT=900`、`SYS_PY=/root/miniconda3/bin/python`。`LIST_ONLY=1 bash get_model_qwen4.sh` 只打印清单，不下载（供 CI 冒烟）。

## SGLang 部署（替代 vLLM）

SGLang 1.0.1 已内置 Qwen4-Exp/Qwen4-Exp-MTP 实现，使用独立环境 `/root/sglang-env`（`torch==2.15.0`、`transformers==5.19.0`、`flashinfer-python==0.7.7`），不会改动 `/root/qwen-env`。默认端口 30000，参数对齐官方 Qwen4-35B-A3B BF16 RTX PRO 6000 + NEXTN（MTP）配方：`--tp 1 --qsa-indexer-dtype fp8_e4m3 --linear-attn-prefill-backend flashinfer --linear-attn-decode-backend flashinfer --mamba-ssm-dtype bfloat16 --speculative-algorithm NEXTN --speculative-num-steps 3 --speculative-eagle-topk 1 --speculative-num-draft-tokens 4 --max-running-requests 48 --reasoning-parser auto --tool-call-parser auto`。

```bash
cd llm/qwen4/linux/latest
bash install_sglang.sh
bash launch_sglang.sh
bash test_sglang_api.sh
bash test_sglang_opencode.sh
```

常用环境变量：`SGLANG_VERSION=1.0.1`、`VENV_DIR=/root/sglang-env`、`PORT=30000`、`SERVED_NAME=qwen4-35b-a3b`、`MAX_RUNNING_REQUESTS=48`、`READY_TIMEOUT=3600`、`KEYFILE=/root/.config/qwen4_api_key`。`CHECK_ONLY=1 bash install_sglang.sh` 和 `PRINT_ONLY=1 bash launch_sglang.sh` 供 CI 冒烟。SGLang 的 `--reasoning-parser auto` 会把思考内容放进 `reasoning_content`（与 vLLM 的 `message.reasoning` 不同）；`test_api.sh` 已兼容两种字段。

## 注意

- 下载约 106 GiB；不要删除 `/root/autodl-tmp/models/Qwen4-35B-A3B` 已有文件，脚本按文件大小自动 `SKIP`/续传。数据盘可用空间小于 30 GiB 时停止扩大下载并先清理。
- Qwen4 需要 `trust-remote-code` 和 `MAX_JOBS=8`（默认 FlashInfer JIT 并行 nvcc 会打爆内存）；`--max-num-seqs 64` 必须保留（默认 1024 超过 Mamba cache blocks=961 会启动失败）。
- Qwen4 的 `--max-model-len auto` 在 RTX PRO 6000 96GB 上自动适配为 1048576（实测）；若更换显存更小的卡，可手动设置更小 `SERVED_NAME`/参数或参考官方配置。
- vLLM 0.36 + `--reasoning-parser qwen4` 下思考内容在 `message.reasoning`（不是 `reasoning_content`），OpenCode 配置的上下文为 `1048576`、输出上限 `8192`。
- 数据模型/权重文件很大，`compiler_script` 同名 workflow 只做语法、模型清单、SGLang PyPI 配方与启动命令冒烟校验，不在 GitHub hosted runner 上执行 GPU 部署。
- SGLang 1.0.1 与 vLLM 依赖版本不同（独立 venv），两者不要共用同一个 Python 环境；SGLang 启动较慢，`READY_TIMEOUT` 默认 3600 秒。