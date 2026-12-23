# APK Test Warning

仅用于 Android APK 的公开测试与故障诊断，不代表正式版本。

## 自动模拟器测试

将待测 APK 作为 **GitHub Pre-release** 发布到本仓库的 Releases：

- 发布后自动启动 Android API 35 模拟器测试。
- 自动选择最新的、含 APK 资产的 Pre-release。
- 自动安装 APK，预置测试运行开关，并通过 UIAutomator 依次打开用户协议与隐私说明、返回、勾选同意并进入，完成首次启动协议流程。
- 先验证并启动公开的 MAIN/LAUNCHER 控制中心，再通过 UIAutomator 定位并点击应用内“屏幕采集”状态行；由应用内部跳转到未导出的 `MainActivity` 并触发系统授权。
- 保存系统授权弹窗与最终系统 UI 树、截图，辅助区分启动失败、未触发采集流程与授权弹窗识别失败。
- 不把点击 Start 当作采集成功：必须确认 dumpsys media_projection 中存在属于目标 APK 的非 null 会话，并确认 ProjectionService 正在运行；第二层单应用选择页仍显示时判定失败。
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

## 2026-12-23 测试判定修正

Run #27 曾显示 Success，但复核 Artifact 后发现系统授权按钮点击后进入第二层 MediaProjectionAppSelectorActivity，dumpsys media_projection 为 null，服务列表为 (nothing)。旧脚本的宽泛 grep 将 Media Projection: null 中的 projection 误当成活动会话，造成假阳性。现已改为严格检查应用归属的活动会话和 ProjectionService；Run #27 不计为屏幕采集通过。完整故障时间线见 [Android-AI-Access 修复记录](https://github.com/ywyh9742/Android-AI-Access/blob/main/fixes/MEDIA_PROJECTION_AND_PROVIDER_CATALOG_2026-12-23.md)。

## 测试边界

云端 API 35 模拟器结果不能替代真实设备验收。设备厂商系统、Android 版本和权限策略可能不同。
