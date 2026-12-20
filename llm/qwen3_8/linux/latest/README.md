# llm/qwen3_8/linux/latest — Qwen3.8-27B BF16 部署与 OpenCode 测试脚本

对应软件：`Qwen/Qwen3.8-27B` 官方 BF16 权重（32 个文件，约 51.77 GiB），vLLM `0.35.0`，OpenCode `v2.6.4`。
默认部署环境：AutoDL RTX PRO 6000 96GB（Linux x86_64，root 用户，工作目录 `/root`）。

## 脚本清单

| 脚本 | 作用 |
|---|---|
| `install_vllm.sh` | 创建 `/root/qwen-env`（Python 3.12），从清华 PyPI 镜像安装 `vllm==0.35.0`、`huggingface_hub`、`openai` 并校验版本/GPU |
| `get_model_qwen3_8.sh` | 从 `hf-mirror.com` 获取 Qwen3.8-27B 官方文件清单，16 路并行、`curl -C -` 断点续传下载到 `/root/autodl-tmp/models/Qwen3.8-27B`，完成后逐文件校验大小 |
| `install_opencode.sh` | 下载并 SHA-256 校验 Node.js `v22.23.5` 和 OpenCode `v2.6.4`（npmmirror + gh-proxy） |
| `launch_vllm.sh` | 启动 vLLM 服务（`qwen-coder`，127.0.0.1:8000，BF16，max-model-len 32768，qwen3_xml 工具解析/qwen3 推理解析）并等待 `/health` 200 |
| `test_api.sh` | 校验 `/v1/models` 鉴权、非流式/流式、Tool Calling、OpenAI SDK |
| `test_opencode.sh` | 写入 `/root/.config/opencode/opencode.json`（指向本地 vLLM）并运行 hello.py 自动生成测试 |

## 推荐执行顺序

```bash
cd llm/qwen3_8/linux/latest
bash install_vllm.sh
bash get_model_qwen3_8.sh
bash install_opencode.sh
bash launch_vllm.sh
bash test_api.sh
bash test_opencode.sh
```

也可按需用环境变量覆盖默认值，例如：`PARALLEL=16 bash get_model_qwen3_8.sh`、`DEST=/data/models/Qwen3.8-27B bash get_model_qwen3_8.sh`、`API_KEY=... bash launch_vllm.sh`。
`LIST_ONLY=1 bash get_model_qwen3_8.sh` 只拉取并打印文件清单，不下载权重（供 CI 冒烟）。

## 注意

- 下载约 52G，默认走 `hf-mirror.com`，耗时约 2 小时；磁盘不足时不要重复下载，用 `DEST` 复用已有目录即可（脚本自动 `SKIP` 已完整文件）。
- 默认 `API_KEY=sk-test` 仅用于 `127.0.0.1` 本地回环测试；对外服务请通过 `API_KEY` 传入强随机 Key 并改用 SSH 隧道访问。
- 首次启动需 FlashInfer sm_120a JIT 编译，约 3–4 分钟；GPU 模式以外执行 `vllm --version` 可能报无法推断设备，属预期现象。
- 本目录脚本面向带 GPU 的 Linux 实机执行；`compiler_script` 的同名 workflow 只做语法与模型清单冒烟校验，不下载 52G 权重。