# 依赖与许可证盘点

本文件记录 PiMac 各端直接依赖的许可证，用于确认与项目主体许可（MIT）的兼容性。

核对时间：2026-12-01。核对方式：读取各包自身元数据（Python 侧 `importlib.metadata` 的 `License-Expression` 字段；Web 侧 `node_modules/<pkg>/package.json` 的 `license` 字段），不依赖第三方汇总库。

> 说明：Python 生态里不少包只填了 `License-Expression`，`License` 字段为空、`Classifier` 里也没有 License 项。遇到这种包，以下记录取自 `License-Expression`，这是更准确的来源。

## 1. picore（Python 运行时依赖）

| 包 | 声明要求 | 实测版本 | 许可证 | 与 MIT 兼容 |
| --- | --- | --- | --- | --- |
| fastapi | `>=0.110` | 0.165.0 | MIT | 是 |
| uvicorn | `>=0.23` | 0.55.0 | BSD-3-Clause | 是 |
| websockets | `>=12` | 17.4 | BSD-3-Clause | 是 |
| pydantic | `>=2.5` | 2.14.4 | MIT | 是 |

## 2. picore（间接依赖实测）

| 包 | 实测版本 | 许可证 | 与 MIT 兼容 |
| --- | --- | --- | --- |
| starlette | 10.0 | BSD-3-Clause | 是 |
| h11 | — | MIT | 是 |
| anyio | — | MIT | 是 |
| click | — | BSD-3-Clause | 是 |
| typing-extensions | — | PSF-2.0 | 是 |
| annotated-types | — | MIT | 是 |
| pydantic-core | — | MIT | 是 |
| idna | — | BSD-3-Clause | 是 |

## 3. picore（dev 依赖）

| 包 | 声明要求 | 许可证 | 与 MIT 兼容 |
| --- | --- | --- | --- |
| pytest | `>=8` | MIT | 是 |
| httpx | `>=0.27` | BSD-3-Clause | 是 |
| jsonschema | `>=4.20` | MIT | 是 |

## 4. web（PWA 依赖）

| 包 | 类型 | 实测版本 | 许可证 | 与 MIT 兼容 |
| --- | --- | --- | --- | --- |
| react | 运行时 | 19.3.1 | MIT | 是 |
| react-dom | 运行时 | 19.3.1 | MIT | 是 |
| @types/react | 开发 | 19.3.3 | MIT | 是 |
| @types/react-dom | 开发 | 19.3.0 | MIT | 是 |
| @vitejs/plugin-react | 开发 | 4.7.0 | MIT | 是 |
| typescript | 开发 | 5.9.3 | Apache-2.0 | 是 |
| vite | 开发 | 6.4.6 | MIT | 是 |
| @testing-library/dom | 开发 | 10.4.2 | MIT | 是 |
| @testing-library/react | 开发 | 16.3.3 | MIT | 是 |
| @testing-library/user-event | 开发 | 14.6.13 | MIT | 是 |
| @testing-library/jest-dom | 开发 | 6.9.1 | MIT | 是 |
| vitest | 开发 | 2.1.9 | MIT | 是 |
| @vitest/coverage-v8 | 开发 | 2.1.9 | MIT | 是 |
| puppeteer-core | 开发 | 23.11.1 | Apache-2.0 | 是 |
| jsdom | 开发 | 31.0.1 | MIT | 是 |

## 5. macos

`macos/Package.swift` 无外部依赖，只依赖系统框架（SwiftUI / AppKit / XCTest）。macOS SDK 与 Swift 工具链自带运行时按 Apple 的授权条款使用，不属于本项目再分发范围。

## 6. 关于 `pi` 二进制

`pi` **不在本仓库内，也不由本项目分发或打包**。PiMac 在运行期以 `pi --mode rpc` 的方式调用用户自行安装的 `pi` 可执行文件，属于对已安装程序的正常调用，不构成再分发。

因此 `pi` 自身的许可证（及其再分发条件）不约束本仓库的许可选择；使用者需要自行获得并遵守 `pi` 的许可。仓库内的 `picore/fake_pi/` 是纯 Python 编写的协议模拟器，仅用于测试，与上游 `pi` 无代码关系。

## 7. 结论

- 全部直接依赖均为 **MIT / BSD-3-Clause / Apache-2.0 / PSF-2.0**，全部为宽松许可，与 MIT 兼容。
- **无 GPL / AGPL / LGPL / MPL 等具有传染性或弱传染性的依赖**，不存在把本项目整体许可拉向 copyleft 的风险。
- Apache-2.0 的两个包（`typescript`、`puppeteer-core`）均为开发期依赖或编译器，不进运行时产物；即便进入，Apache-2.0 与 MIT 单向兼容，只需保留其 NOTICE 与许可声明。
- BSD-3-Clause 要求保留版权声明与免责声明，MIT 项目在 `node_modules` / 虚拟环境不随仓库分发的前提下无额外义务；若未来打包整包分发，需一并附带第三方许可清单。

## 8. 维护方式

依赖升级后请重跑以下命令并更新本文件：

```bash
# Python
cd picore && .venv/bin/python -c "
import importlib.metadata as m
for n in ['fastapi','uvicorn','websockets','pydantic','starlette']:
    d = m.metadata(n)
    print(n, d.get('Version'), d.get('License-Expression') or d.get('License'))
"

# Web
cd web && node -e "
const fs=require('fs');
for (const d of ['react','react-dom','typescript','vite','vitest','puppeteer-core','jsdom']) {
  try { console.log(d, JSON.parse(fs.readFileSync('node_modules/'+d+'/package.json')).license); } catch(e) {}
}
"
```
