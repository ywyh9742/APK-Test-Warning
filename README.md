# APK Test Warning

仅用于 Android APK 的公开测试与故障诊断，不代表正式版本。

## 自动模拟器测试

将待测 APK 作为 **GitHub Pre-release** 发布到本仓库的 Releases：

- 发布后自动启动 Android API 35 模拟器测试。
- 自动选择最新的、含 APK 资产的 Pre-release。
- 自动安装 APK，预置测试运行开关，并通过 UIAutomator 依次打开用户协议与隐私说明、返回、勾选同意并进入，完成首次启动协议流程。
- 先验证并启动公开的 MAIN/LAUNCHER 控制中心，再通过 UIAutomator 定位并点击应用内“屏幕采集”状态行；由应用内部跳转到未导出的 `MainActivity` 并触发系统授权。
- 保存系统授权弹窗的 UI 树和模拟器截图，辅助区分启动失败、未触发采集流程与授权弹窗识别失败。
- 保存控制中心 UI 树与截图；不从 adb shell 直接启动未导出的 Activity，避免绕过 Android 组件导出限制。
- 采集崩溃日志、进程退出原因、前台服务与 MediaProjection 状态。
- 测试结果保存在对应 GitHub Actions run 的 Artifact 中，保留 14 天。

通常不需要再手动点击 Run workflow。

## 手动重跑

打开 [Actions](../../actions/workflows/android-emulator-test.yml)，选择 **Run workflow**。手动运行会测试最新的 Pre-release APK。

## 发布要求

- APK 必须作为 Release asset 上传，不能只放在源码目录。
- 每次测试发布使用新的 tag。
- 建议标记为 Pre-release。
- 不需要仓库密钥或私有仓库 Token。

## 测试边界

云端 API 35 模拟器结果不能替代真实设备验收。设备厂商系统、Android 版本和权限策略可能不同。
