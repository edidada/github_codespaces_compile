# os/openharmony/linux/latest

OpenHarmony（OpenHarmony-6.1-Release 标准系统构建链）整机编译，输出 `out/<product>/packages/phone/images` 下的镜像集。

- 源码：`repo init -u https://gitcode.com/openharmony/manifest.git -b OpenHarmony-6.1-Release --depth=1`，`repo sync -c --no-tags`（492 个仓）
- 产品：默认 `rk3568_mini_system`（标准系统构建链上的最小产品集），可切 `rk3568`
- 依赖：`build/prebuilts_download.sh` 拉 clang/node/python 预编译工具链
- 产物：`_openharmony_build/artifacts/openharmony-<product>-images.zip`

**必须在 16 GB 内存 / 4 vCPU 级别以上的 Linux runner 上跑，且先清理盘上预装大件**（脚本里已做：删 dotnet、Android SDK、hostedtoolcache、docker 镜像）。

本地复现：

```bash
git clone -b os/openharmony/linux/latest https://github.com/edidada/github_codespaces_compile.git
cd github_codespaces_compile
OH_BRANCH=OpenHarmony-6.1-Release PRODUCT=rk3568_mini_system bash os/openharmony/linux/latest/get_openharmony.sh
```
