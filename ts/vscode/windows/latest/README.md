# VS Code (Code - OSS) — Windows x64 latest

- Foundation catalog: oss
- Source repository: https://github.com/microsoft/vscode.git
- Checkout ref: repository default branch (`main`)
- Detected language: TypeScript / Electron
- Build policy: no official open-source Windows binary exists, so it is built from source — Node pinned to `.nvmrc` (win-x64), `pnpm` 12 install, `pnpm run gulp vscode-win32-x64-min`, then the produced `VSCode-win32-x64` tree is zipped into `VSCode-win32-x64.zip` as the artifact.

Windows jobs in this repository use PowerShell scripts instead of the bash `tools/foundations/build_project.sh` path, hence `build_vscode.ps1`.

The branch and path follow `编程语言/软件名称/操作系统/版本`. A failing native build is kept visible in GitHub Actions and is repaired with project-specific prerequisites or commands rather than being reported as a pass.
