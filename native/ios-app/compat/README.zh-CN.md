# Poki：iOS 17.1.1 越狱兼容版

## 为什么不能只改最低系统版本

这次提供的 Poki 源码以 iOS 18.0 为 App 下限。它的开发者镜像/远程连接路径还要求 iOS 17.4 或更新版本。界面中有 iOS 18 的滚动、网格渐变和控制中心组件，PiSwift 也使用 iOS 18 的 Synchronization.Mutex。因此，改 IPA 的 MinimumOSVersion，或者加一个伪装系统版本的插件，不等于兼容。

这个独立版本保留 Poki 的聊天和任务执行主体，将手机操作交给 **IcliKit 1.0.0**：这是 Apelin 使用的同一个越狱设备库，而不是把 Apelin 的 IDE、编译工具链和后台服务整个搬过来。

- 原版工程仍然要求 iOS 18，不受兼容目标影响。
- 兼容目标以 iOS 17.0 编译，目标设备是用户的 iOS 17.1.1；不代表其他系统和越狱组合都已测试。
- 不需要 Poki Runner、开发者镜像、配对文件或本地开发者 VPN。
- 没有新增全局 SpringBoard 注入、root 守护进程或网络控制端口；因此无需另造一个 Theos 插件。
- PiSwift 固定原始提交，只给实际使用的两个模块替换旧系统不具备的锁；不整体降低其他第三方库要求。

## 安装：只适用于活动中的兼容越狱环境

产物包含同一 App 的三种封装，选择一种安装即可：

| 文件 | 适用情况 |
| --- | --- |
| `Poki_*_ios17_*.ipa` | 能保留并实际授予私有权限的越狱感知安装器 |
| `Poki_*_ios17_*_roothide.deb` | RootHide bootstrap 的包管理器 |
| `Poki_*_ios17_*_rootless.deb` | `/var/jb` Rootless bootstrap 的包管理器 |

**普通 Apple ID/AltStore/Sideloadly 重新签名不能授予这里需要的私有权限。** IPA 是越狱专用，不是给未越狱 17.1.1 的通用侧载包，也不包含越狱或 CoreTrust 漏洞。安装器如果删除了私有权限，可能拒绝启动、闪退或看屏/输入失败；此时请使用与你的 bootstrap 对应的 DEB，不要反复改系统版本号。

DEB 安装的也是本 App，不是需要全局注入的外挂插件。安装时仅刷新自身图标注册，不执行注销或重启设备。App 显示为 **Poki iOS 17**，Bundle ID 为 `nz.zheha.poki.ios17`，与原版的资料、钥匙串和 App Group 分开；不会迁移或删除原版聊天和配置。第一次需要重新配置模型账户/API。

安装后：

1. 确认越狱/Bootstrap 处于活动状态，打开“Poki iOS 17”。
2. 配置模型提供商，并按原界面需要设置后台保活权限。
3. 手动开启 Poki。开启前不允许本地后端发送输入；关闭后立即撤销输入许可。
4. 先用不涉及支付、发消息或个人资料的任务检查：打开系统计算器、读取界面、点一个数字、回到主屏。
5. 不要通过上游普通版本的自动更新覆盖此兼容构建；后续更新应继续使用本分支产物。

## 明确的能力边界

- 目标能力：任务中的截图、AX 界面读取、单指点按/长按/滑动、文字输入、Home/锁屏按钮和应用启动。
- IcliKit 给出的 AX 树是扁平数据；适配器不会杜撰父子层级、键盘焦点、占位符或安全文本框语义。缺失的信息会明确拒绝，复杂的清空/重输场景可能需要后续设备适配。
- 目前不支持多指手势、Duo/分屏控制和自动输入设备解锁密码。锁屏、目标变化、几何变化或前台身份无法核实时拒绝操作。
- **后台 Screen History 暂不移植**：它使用另一套开发者 audit 服务，不是任务中的看屏。兼容版设置中明确禁用此开关；聊天/任务的即时读取走 IcliKit。
- iOS 18 的控制中心 Control Widget 在 iOS 17 不显示；网格渐变、滚动跟随和弹层尺寸有旧系统回退。iOS 18 以上继续使用原生实现。
- 本版有设备级看屏与输入权限，不适合安装不可信修改版本。没有添加任意任务端口、keybag/设备密码读取、root 执行、重启或包安装权限。

## 构建与验证

独立工作流：`.github/workflows/ios17-jailbreak.yml`，可在 GitHub Actions 手动运行。

```sh
python3 -m unittest discover -s native/ios-app/scripts -p 'test_prepare_ios17_dependencies.py' -v
python3 native/ios-app/scripts/prepare-ios17-project.py
python3 native/ios-app/scripts/check-ios17-compat.py
xcodegen generate --spec native/ios-app/project-ios17.generated.yml
```

使用支持当前源码的 Xcode/Swift 工具链构建，不是用 iOS 17 的旧 SDK 强行编译。签名打包脚本会检查 App 和内嵌二进制的最低系统版本、独立 Bundle ID、实际签入的权限和产物 SHA-256。Actions 编译成功只证明构建通过，**不等于 iOS 17.1.1 真机已运行成功**；产物 `BUILD-INFO.json` 明确保留 `deviceTested: false`。

如果仍闪退，请提供该兼容版对应的 `.ips` 崩溃日志，以及具体机型、越狱/Bootstrap 和安装方式；仅凭“打开就退出”无法区分 dyld 缺符号、安装器签名处理、权限拒绝或实际代码错误。

Apelin 和 IcliKit 的 MIT 许可随 App 一同分发，见 `Licenses/Apelin-IcliKit.txt`。
