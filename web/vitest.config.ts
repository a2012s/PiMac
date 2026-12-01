import { defineConfig } from 'vitest/config';

/**
 * 单测配置（与 vite.config.ts 分开：测试不需要 proxy / build 目标）。
 *
 * - environment: jsdom —— connection.ts 依赖 window.localStorage / location，
 *   组件用例也要真实 DOM。
 * - include 除 .test.ts 外还含 .test.tsx：本轮起有组件测试。
 * - setupFiles 统一挂 jest-dom 断言与 RTL cleanup（见 tests/setup.ts）。
 * - 不加载 @vitejs/plugin-react：组件测试只需要 esbuild 的 automatic JSX，
 *   而 vitest 2 自带一份 vite（与根目录 vite 6 不是同一实例），挂根目录的
 *   react 插件会让两套 vite 的类型定义互相打架（tsc 直接报 Plugin 类型不兼容）。
 *   实测不挂插件也能正常转译 .tsx，少一层依赖更稳。
 * - coverage: v8 原生覆盖率，统计范围只圈 src/ 下的运行时代码。
 *   **本轮不设 thresholds**：先拿到基线数字，门禁只做 report-only，
 *   等基线稳定后再谈硬门槛，否则第一天就会因为没测到的 UI 分支拦住所有人。
 */
export default defineConfig({
  test: {
    environment: 'jsdom',
    include: ['tests/**/*.test.ts', 'tests/**/*.test.tsx'],
    setupFiles: ['tests/setup.ts'],
    reporters: 'dot',
    coverage: {
      provider: 'v8',
      include: ['src/**/*.{ts,tsx}'],
      exclude: [
        // 纯类型声明，运行时没有可执行语句，统计进来只会拉低分母
        'src/**/*.d.ts',
        // 协议类型文件：只声明服务端契约的字段形状，无运行时代码
        'src/protocol.ts',
      ],
      reporter: ['text', 'json-summary'],
      reportsDirectory: './coverage',
    },
  },
});
