# erhai-face

为 **OnePlus Pad 2 Pro (`onepluspad-2pro-macos`)** 打造的轻量原生人脸识别周边工具，补齐无指纹、无原深感摄像头平板在 macOS 下的日常解锁体验。

> [!WARNING]
> **安全与隐私边界（请先阅读）**
> - 本工具基于**普通前置 2D RGB 摄像头**（无红外 / 无 3D 结构光），仅图日常便利，**防不住照片、视频或屏幕翻拍**，不等同于 Apple Face ID。
> - 一加平板 2 Pro 没有 Apple Secure Enclave (SEP)，解锁密码托管在**普通软件保护的 macOS Keychain**（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`），代码里**没有任何明文密码**。
> - **永远保留密码兜底**：无论守护进程是否崩溃、摄像头是否异常、是否暂停，`sudo` PAM 模块一律 fail-open（返回 `PAM_IGNORE`），锁屏与系统弹窗原本的密码输入框始终正常可用。

## 演示视频

https://github.com/user-attachments/assets/c250ffd6-9d6d-4e3a-b42a-3a1a007a3cb2

> 实拍画面源自一加平板 2 Pro（`onepluspad-2pro-macos` v1.1.0，macOS 27.3.1），Apple 账户姓名与设备序列号已打码脱敏。

## 实测环境

- 机型：OnePlus Pad 2 Pro（Snapdragon 8 Elite `sm8750`，无 SEP / Touch ID / ANE）
- 系统：已实测 **`onepluspad-2pro-macos` v1.1.0 / v1.2.0**（macOS 27.3.1，Build `26C91`，SIP 开启），并适配 **v1.3.0** 相机权限变化
- 摄像头：`SC820CS` 前置（`1280×960 420v`）；默认后端优先使用 **AVFoundation**（`v1.3.0` 起 `erhai-camera` 仅限 `sudo` 调用）
- 识别引擎：**ONNX Runtime**（`YuNet` 人脸检测 `640×640` + `w600k_mbf` ArcFace 512 维特征），另保留 macOS 原生 `Vision` 作为可选回退

> **上游 `v1.3.0` 兼容性提示**
> - `onepluspad-2pro-macos` `v1.3.0`（commit `7d984b2`，#1279）已根治关流后电源回读竞态导致的 `0xe00002d5` 相机持续报忙问题；若你在旧版驱动上仍偶发该错误，`erhai-face` 也会快速退出并退避冷却。
> - `v1.3.0` 加强了相机访问控制：应用需经系统授权后通过 AVFoundation 访问摄像头，命令行 `erhai-camera` 需 `sudo`。因此 `erhai-face` 的 `auto` 后端默认优先 AVFoundation；仅在显式指定 `--backend erhai` 或 AVFoundation 不可用时才回退 `erhai-camera`。

## 功能与实测速度

1. **锁屏唤醒自动解锁**：监听 `IORegisterForSystemPower`（`kIOMessageSystemWillPowerOn`）、`IODisplayWrangler` / `NativeGopDisplay`、`com.apple.screensaver.didstop`，并在**仅锁屏且未休眠**时启用 `250ms` 活动监听（覆盖纯熄屏状态下的键鼠唤醒，进入整机睡眠即停止不耗电）；搭配内存缓存 Keychain（`keyMs=0`），首帧命中总耗时约 **`332–445ms`**（AI 推理仅 **`~18ms`**）。
2. **终端 `sudo` 人脸认证**：通过 OpenPAM 模块 `/usr/local/lib/pam/pam_erhaiface.so` 接入 `/etc/pam.d/sudo_local`（不碰 `/usr/lib/pam/`，系统更新不丢失），经 Unix Socket RPC（`VERIFY` / `VERIFY_JSON`）复用常驻热备守护进程，实测 **`~314–388ms`**；SSH 会话与非 TTY 环境自动跳过。
3. **系统 GUI 密码弹窗自动刷脸**：采用三层辅助功能检测（`systemWide` → `frontmost` → 常态 `1.2s` 节流的 `CGWindowListCopyWindowInfo`），监测 `/System/` 可信授权弹窗的 `AXSecureTextField`（含 `SecurityAgent`、`SecurityAgentHelper`、`LocalAuthenticationRemoteService`、`CoreServicesUIAgent`、`UserNotificationCenter`、`LocalAuthentication.UIAgent`、`AuthorizationPromptService`、`MCXDiskAuthorization` 与系统设置「隐私与安全性」`com.apple.settings.PrivacySecurity.extension`；刻意排除「用户与群组」改密码框和 `NetAuthAgent` 网络密码框），二次校验焦点后自动填入并回车；同一弹窗仅触发一次，可随时关闭（`guiAuthEnabled=false`）。
4. **Glance 风格动画 HUD**：使用 [`jonnyoo/glance`](https://github.com/jonnyoo/glance)（MIT）动画资源与 SkyLight 锁屏浮层方案，优先锚定到内置屏幕（PR #2，感谢 @GitZhaoo），避免外接显示器时 HUD 偏移。
5. **严格释放摄像头**：空闲时摄像头完全关闭；单次识别有严格帧数与超时上限；监听锁屏、息屏（`kIOMessageDeviceWillPowerOff`）和休眠（`kIOMessageSystemWillSleep`）事件，立刻中止抓帧并异步 `stopRunning()`，不拖累待机功耗。
6. **本地隐私保护**：原始照片仅在内存中处理（`erhai-camera` 回退路径写入 `0700` 临时目录后立即删除），磁盘仅保存 `0600` 权限的人脸特征向量（`~/.config/erhai-face/templates.json`）。

## 依赖

- macOS 命令行工具（`swiftc`、`clang`）
- Homebrew [`onnxruntime`](https://formulae.brew.sh/formula/onnxruntime)：

```bash
brew install onnxruntime
```

## 快速安装

```bash
# 1. 下载 ONNX 模型权重（仓库本身不包含模型文件）
make download-models

# 2. 编译 erhai-face 与 pam_erhaiface.so
make

# 3. 安装二进制、模型、动画资源与 sudo PAM 模块
make install-sudo

# 4. 测试摄像头与人脸检测（不保存照片）
erhai-face test-camera

# 5. 录入人脸（默认 5 张；后续再次运行会自动追加，无需删除旧模板）
erhai-face enroll --samples 5

# 6. 验证识别效果与距离分值
erhai-face verify --verbose

# 7. 新开一个终端窗口测试 sudo
sudo -k && sudo echo OK
```

### 启用锁屏自动解锁 & 系统授权弹窗

```bash
# 1. 将登录密码存入普通 macOS Keychain（不回显、不落明文文件）
erhai-face set-password

# 2. 安装并启动后台守护进程
make install-daemon

# 3. 在「系统设置 → 隐私与安全性」中确认授权：
#    - 辅助功能：允许 /usr/local/bin/erhai-face（用于锁屏输入与弹窗识别）
#    - 摄像头：守护进程首次启动时会自动弹出授权请求（或运行 erhai-face request-camera）
```

## 可选：图形化人脸录入（实验性）

先按上面的步骤安装 ONNX 模型及命令行工具。使用 macOS 15 或更新版本及相应的命令行工具，在仓库根目录执行：

```bash
bash Enrollment/build.sh
mkdir -p "$HOME/Applications"
ditto "build/staging.noindex/人脸录入.app" "$HOME/Applications/人脸录入.app"
open "$HOME/Applications/人脸录入.app"
```

构建脚本通过 `brew --prefix onnxruntime` 查找依赖，生成图标、本地签名的应用，并运行测试。测试使用临时模板库和合成数据，不启动摄像头。构建目录使用 `.noindex` 避免聚焦搜索重复索引。重新签名后可能需要再次授予摄像头权限。

应用、Dock 图标和识别弹窗（HUD）共用同一枚「四角取景框＋发光笑脸」标志；HUD 保留原来的黑色灵动岛/MP4 动画与缩小尺寸，只替换内部标志，并在成功/失败时改变色调。`README` 里的应用构建不会自动重编命令行守护程序；要让 HUD 也使用当前版本，请再执行：

```bash
make -s ORT_INC="$(brew --prefix onnxruntime)/include/onnxruntime" ORT_LIB="$(brew --prefix onnxruntime)/lib"
sudo install -m 0755 -o root -g wheel build/erhai-face /usr/local/bin/erhai-face
sudo install -m 0644 -o root -g wheel Resources/hud-mark.png /usr/local/share/erhai-face/hud-mark.png
launchctl kickstart -k "gui/$(id -u)/com.erhai.face-unlock"
```

- 点「开始录入」，依次正视、左转、右转、抬头、低头。软件根据面部区域自动调整亮度，必要时可拖动滑块微调。过曝或过暗丢失的细节无法恢复。
- 每个方向连续取得三帧合格画面后选取其中最清晰的一帧。已有模板时，正面样本必须匹配已有用户，其余角度与本次正面样本比对。五个方向全部完成后才追加到当前用户的模板库；中途取消不保存。
- 有样本时可点「测试识别」，通过已运行的 `unlock-daemon` 的 `VERIFY_JSON` 接口比对**全部已存样本**，显示结果和耗时。测试不输入密码，也不修改模板。录入窗口的亮度调整不影响后台验证。
- 垃圾桶会在确认后**清空所有样本**，包括命令行录入的样本。重新录入前请使用密码。请勿同时在其他窗口或命令行修改模板。

这是一种采样引导方式，不提供活体检测。角度、清晰度和身份一致性均为估计值，仍有误判风险。工具使用本地 ONNX 模型，不支持 Vision 特征模板的迁移。删除应用时可直接将其移到废纸篓，模板由 `erhai-face` 共享管理。

## 常用配置与调试

```bash
erhai-face status                                # 查看状态、模板数、权限与开关
erhai-face pause / resume                        # 临时暂停 / 恢复（立即回退纯密码）
erhai-face enroll --name morning --samples 3     # 不同光线下追加样本（免重启热加载）
erhai-face config --set minMeanBrightness=0.03   # 暗光环境放行早帧自动曝光
erhai-face config --set guiAuthEnabled=false     # 关闭系统 GUI 弹窗自动刷脸
erhai-face config --set onnxThreshold=1.05       # 调整 ONNX 欧氏距离阈值（越小越严）
erhai-face config --set onnxMinCosine=0.45       # 调整 ONNX 余弦相似度下限（越大越严）
erhai-face config --set hudStyle=minimal         # 切换动画样式：original / minimal
erhai-face hud-demo                              # 预览动画效果
tail -f ~/.config/erhai-face/daemon.log          # 查看识别耗时、抢跑与坐标日志
```

## 一键卸载（彻底清理）

```bash
# 交互式卸载（停止守护进程、移除 sudo PAM、清除 Keychain 密码、删除二进制与资源）
make uninstall

# 或连同本地配置、人脸模板和日志一起彻底删除
bash scripts/uninstall-all.sh --purge
```

卸载后锁屏、`sudo` 和系统授权弹窗会**立即恢复原生密码输入**。如需顺便清理授权列表，可在「系统设置 → 隐私与安全性 → 辅助功能 / 摄像头」中手动移除 `erhai-face`。

## 已知限制与说明

- 本项目使用 ad-hoc 本地签名（`com.erhai.face-unlock`）；每次重新编译覆盖 `/usr/local/bin/erhai-face` 后，macOS 可能会重新提示一次辅助功能 / 摄像头 / 钥匙串确认。
- 无法替代依赖 SEP 硬件的原生 Touch ID 接口（如 Apple Pay、App 内 `LAContext` 生物识别开关、FileVault 开机解密）。
- SSH 会话自动禁用人脸认证，防止远程绕过。

## 致谢与协议

- 本项目代码采用 [MIT License](LICENSE)。
- `Resources/` 下的 Face ID 风格动画资源与锁屏浮层实现参考自 [`jonnyoo/glance`](https://github.com/jonnyoo/glance)（见 [Resources/GLANCE_LICENSE.txt](Resources/GLANCE_LICENSE.txt)，MIT）与 [`Lakr233/SkyLightWindow`](https://github.com/Lakr233/SkyLightWindow)（MIT）。
- 模型权重需通过 `scripts/download-models.sh` 自行从上游获取，**未随仓库分发**：
  - `yunet.onnx`：[OpenCV Zoo (`face_detection_yunet_2023mar.onnx`)](https://github.com/opencv/opencv_zoo)（Apache-2.0）
  - `w600k_mbf.onnx`：[InsightFace `buffalo_s`](https://github.com/deepghs/insightface)（请遵守上游非商用研究许可条款）
