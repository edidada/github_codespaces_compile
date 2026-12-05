# VS Code (Code - OSS) — macOS latest

- Foundation catalog: oss
- Source repository: https://github.com/microsoft/vscode.git
- Checkout ref: repository default branch (`main`)
- Detected language: TypeScript / Electron
- Build policy: no official open-source macOS binary exists, so it is built from source — Node pinned to `.nvmrc` (darwin-arm64 on Apple Silicon runners), `pnpm` 12 install, `pnpm run gulp vscode-darwin-<arch>-min`, then the produced `VSCode-darwin-<arch>` bundle is packed with `ditto` into `VSCode-darwin-<arch>.zip` as the artifact.

The branch and path follow `编程语言/软件名称/操作系统/版本`. A failing native build is kept visible in GitHub Actions and is repaired with project-specific prerequisites or commands rather than being reported as a pass.
