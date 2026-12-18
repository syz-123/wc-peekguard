# WC PeekGuard

**在公共场合，给微信加一层防偷瞄的遮罩。**

在开放工位、课堂或咖啡馆，微信闲置默认 15 秒，聊天窗口就会自动盖上 🙈。回来把手指往 Touch ID 上一贴，就能接着聊。

**[下载最新版 ZIP](https://github.com/syz-123/wc-peekguard/releases/latest/download/WCPeekGuard.zip)** · [一行命令安装](#终端安装) · [English setup](docs/getting-started-en.md)

macOS 14+ · Apple Silicon 与 Intel · 免费开源

<img src="docs/hero.png" width="820" alt="微信窗口上的 WC PeekGuard 遮罩和 Touch ID 提示">

> **English** — Keep WeChat chats out of sight in shared spaces. WC PeekGuard covers the window after 15 seconds of inactivity by default. Touch ID brings it back. Choose 5, 15, 30 or 60 seconds in the menu bar. The app follows your preferred language, with Simplified Chinese and English available. [Download for macOS](https://github.com/syz-123/wc-peekguard/releases/latest/download/WCPeekGuard.zip).

## 安装

1. 下载 ZIP，解压后把 `WC PeekGuard.app` 拖进「应用程序」，再打开。
2. 如果 macOS 提示无法验证开发者，确认文件来自本项目的 [GitHub Release](https://github.com/syz-123/wc-peekguard/releases/latest)，再到「系统设置 → 隐私与安全性」选择「仍要打开」。App 使用临时签名，尚未经过 Apple 公证。
3. 菜单栏出现 🙈 就可以用了。[查看新手指南](docs/getting-started.md)

### 终端安装

```bash
curl -fsSL https://raw.githubusercontent.com/syz-123/wc-peekguard/main/install.sh | bash
```

如果终端连不上 GitHub，用浏览器下载 ZIP 就能继续。想离线用脚本安装，可从 Release 同时下载两个文件（`WCPeekGuard.zip` 和 `install.sh`），然后运行 `bash ~/Downloads/install.sh --from ~/Downloads/WCPeekGuard.zip`。

## 日常使用

- **闲置后遮挡**：想盖得快一点，选 5 秒；读长消息时想多留一点时间，选 30 或 60 秒。默认 15 秒，改过就会记住。
- **解锁**：微信留在前台时，红色指纹提示会自动出现。Touch ID 用不了，可以在遮罩上选择「使用 Mac 密码」。
- **语音与阅读**：macOS 14.2+ 可在微信前台语音输入时延后遮挡。支持微信、豆包与系统听写的已知音频进程，其他工具可在「语音输入」添加 App 或开启兼容模式。阅读时移动鼠标也会计时，静静看文章可选「阅读 5 分钟」，切走微信即恢复。
- **暂停与自启**：🙈 表示保护开启，🐵 表示暂停。需要时在菜单里暂停或恢复，也可以主动开启「登录时启动」。简体中文和英文跟随系统首选语言。

| 公共场合防偷瞄 | 闲置自动遮挡 | 四档时长与暂停 |
| :---: | :---: | :---: |
| <img src="docs/gallery/public-spaces.jpg" width="240" alt="咖啡馆防偷瞄使用场景示意"> | <img src="docs/gallery/auto-cover-touch-id.jpg" width="240" alt="微信窗口自动遮挡与 Touch ID 解锁示意"> | <img src="docs/gallery/idle-time-pause.jpg" width="240" alt="5、15、30、60 秒与暂停保护示意"> |

手机远程解锁需要你记得主动操作。WC PeekGuard 在你忘了锁屏时也会按闲置时间遮上微信。它只保护微信窗口，离开电脑较久时仍可用 macOS 锁屏。

App 不联网，不读取聊天内容，也不申请屏幕录制、辅助功能或输入监控权限。源码采用 [MIT 许可证](LICENSE)。

## 从源码构建

在 Mac 上安装 Xcode 命令行工具后，运行 `./build.sh`。ZIP 会生成在 `dist/`。
