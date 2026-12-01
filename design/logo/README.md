# 应用图标资产

PiMac 的品牌图标，方案 ③（macOS 窗口轮廓 + 标题栏三圆点 + 终端提示符）。

构图约定：画面里只有窗口轮廓、标题栏三圆点、标题栏分隔线、终端提示符（> 加短横）。
不放 π 等任何字母或文字符号——缩到 16/32 px 时文字会糊成噪点，也和后端名 `picore` 的
字形无关。提示符在分隔线以下的空白区垂直居中（上下留白各约 185/184 px），主体水平居中。

## 文件

| 文件 | 用途 |
| --- | --- |
| `logo-1024.png` | 母版，1024×1024 |
| `logo-{512,256,128,64,32,16}.png` | 通用尺寸位图 |
| `AppIcon.iconset/` | macOS 图标集（10 件套：16/32/64/128/256/512 各含 @1x、@2x） |
| `AppIcon.icns` | 由 iconset 编译，`deploy/make_app_bundle.sh` 会装进 `PiMac.app/Contents/Resources/` |

## 图标如何进入 app

`deploy/make_app_bundle.sh` 在打包时执行两件事：

1. 把 `AppIcon.icns` 复制到 `Contents/Resources/AppIcon.icns`；
2. 在 `Contents/Info.plist` 写入 `CFBundleIconFile = AppIcon`。

脚本对缺失图标、plist 字段缺省、资源缺失都是硬失败（不是警告），避免打出一个在
Dock 里顶着通用图标却没人发现的包。

## 改图后要重新生成

只改 `AppIcon.iconset/` 里的 PNG 时，需要重编 icns：

```sh
cd design/logo
iconutil -c icns AppIcon.iconset -o AppIcon.icns
```

web 端图标（`web/public/icons/`）由同一母版缩放产出，与 `AppIcon.iconset/` 保持同源，
改母版时两边都要重出，否则浏览器标签页和 Dock 会各显示一个样子。
