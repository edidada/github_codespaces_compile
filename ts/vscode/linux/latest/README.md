# VS Code (Code - OSS) — Linux latest

- Foundation catalog: oss
- Source repository: https://github.com/microsoft/vscode.git
- Checkout ref: repository default branch (`main`)
- Detected language: TypeScript / Electron
- Build policy: the open-source edition ships no official Linux binaries, so it is built from source — Node pinned to the repository `.nvmrc`, `yarn` install, `yarn gulp vscode-linux-x64`, then the produced `VSCode-linux-x64` tree is packed into `VSCode-linux-x64.tar.gz` as the artifact.

The branch and path follow `编程语言/软件名称/操作系统/版本`. A failing native build is kept visible in GitHub Actions and is repaired with project-specific prerequisites or commands rather than being reported as a pass.
