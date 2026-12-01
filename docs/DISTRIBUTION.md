# 分发与代码签名现状

本文件说明 PiMac 的 macOS 产物在「分发到别人电脑」这件事上的真实限制，以及从源码到可双击运行的路径。

## 1. 现状：能打包，但不具备正式分发条件

`deploy/make_app_bundle.sh` 能组装出一个可双击运行的 `PiMac.app`，但它做的是 **ad-hoc 签名**：

```
codesign --force --deep --sign - PiMac.app
```

ad-hoc 签名的作用只是让 macOS 认为「这个包的内部文件没被改动过」，它**不带任何开发者身份**。产物自检可见：

```
codesign -dv macos/.build/app/PiMac.app 2>&1 | head -6
# Signature=adhoc
# TeamIdentifier=not set
```

构建本机 `security find-identity -v -p codesigning` 为 0 个有效身份，因此：

- 不能做 Developer ID 正式签名
- 不能 `xcrun notarytool submit` 公证
- 不能 `xcrun stapler staple` 装订票据
- 公证失败也就没有 DMG 分发的意义（DMG 只是容器，不能绕过签名要求）

## 2. 别人下载后会发生什么

如果你的产物通过网盘、AirDrop、浏览器下载传到另一台 Mac，文件会带上 `com.apple.quarantine` 扩展属性。首次打开时 Gatekeeper 会拦下：

> 「PiMac」无法打开，因为 Apple 无法检查其是否包含恶意软件。

这不是崩溃，也不是安全漏洞，是 macOS 对未公证应用的默认策略。

## 3. 三种实际可行的使用方式

### 方式 A：从源码构建（推荐，无任何警告）

```bash
git clone https://github.com/a2012s/PiMac.git
cd PiMac
bash deploy/make_app_bundle.sh
open macos/.build/app/PiMac.app
```

本机编译的产物不会被打上 quarantine 属性，因此不会触发 Gatekeeper 拦截。这是目前最干净的方式，代价是需要装 Xcode command line tools 与 Swift 工具链。

### 方式 B：手动放行下载到的 .app

```bash
xattr -dr com.apple.quarantine /path/to/PiMac.app
```

或者图形界面：右键 → 打开 → 再次确认「打开」；或在「系统设置 → 隐私与安全性」底部点「仍要打开」。

这相当于你亲手为一个未验证的应用担保，请只对自己构建或信任来源的包这么做。

### 方式 C：未来补齐正式分发链路（未做）

要真正做到「下载即用」，需要：

1. 加入 Apple Developer Program，取得 Developer ID Application 证书
2. 用 `codesign --options runtime --timestamp --sign "Developer ID Application: ..."` 签名（必须开 hardened runtime）
3. 打包 DMG 或 PKG，并对其一并签名
4. `notarytool submit --wait` 公证
5. `stapler staple` 把票据装订到产物上
6. 校验：`spctl -a -vvv -t install PiMac.app` 应返回 `accepted`

以上都没有做，属于已知限制而非缺陷。

## 4. 运行时还有一层限制

即使签名问题解决，PiMac 仍依赖用户自己安装的 `pi` 可执行文件（见 [DEPENDENCIES.md](./DEPENDENCIES.md) §6）。PiMac 不打包、不分发 `pi`，因此「装上 PiMac 就能用」并不成立——还需要装 `pi` 并配置 provider 密钥。

另外首次运行时系统会弹出网络访问、通知、登录项等授权请求（TCC），这属于正常行为，需要在「系统设置 → 隐私与安全性」里逐项确认。

## 5. 结论

- 开源可用，不等于「开箱即用」。
- 当前定位是**面向开发者的本地工具**：从源码构建是最佳路径。
- 正式分发链路（签名 / 公证 / DMG）已在 [CHANGELOG.md](../CHANGELOG.md) 的「计划中」列出，尚未实现。
