# WC PeekGuard 安装与使用

## 安装

1. [下载 WCPeekGuard.zip](https://github.com/syz-123/wc-peekguard/releases/latest/download/WCPeekGuard.zip)。支持 macOS 14+ 的 Apple Silicon 和 Intel Mac。
2. 解压，把 `WC PeekGuard.app` 拖进 Finder 的「应用程序」，打开它。Safari 如果已经解压，直接使用下载文件夹里的 App。
3. 如系统提示无法验证开发者，先确认 ZIP 来自本项目的 [GitHub Release](https://github.com/syz-123/wc-peekguard/releases/latest)，再到「系统设置 → 隐私与安全性」选择「仍要打开」。受管理的 Mac 可以向管理员确认安装策略。
4. 看到菜单栏的 🙈，就装好了。

喜欢终端的话，可用 [README 里的一行命令](../README.md#终端安装)。终端安装的 App 在 `~/Applications`，浏览器下载后手动拖入的 App 在 Finder 的「应用程序」。

## 使用

- 微信留在前台，默认闲置 15 秒后自动遮住。看到红色指纹提示时直接放手指。Touch ID 不可用时，点遮罩上的「使用 Mac 密码」。
- 点菜单栏 🙈，从「闲置后遮挡」选 5、15、30 或 60 秒。微信还没被遮住时，从修改后重新计时。已经遮住的窗口会保持遮挡，解锁后下一轮用新时长。
- 选「暂停保护」会显示 🐵，选择「恢复保护」会重新计时。微信已经遮住时，暂停前会要求认证。
- 想让 App 登录后自动出现，在菜单勾选「登录时启动」。菜单和提示支持简体中文与英文，跟随 macOS 的首选语言。

## 升级与卸载

浏览器安装的用户先退出 App，再用新版替换原来的 App。一行命令安装的用户重新运行安装命令即可。卸载前如果开启过登录自启，先在菜单里关闭，再退出 App，并把它拖进废纸篓。
