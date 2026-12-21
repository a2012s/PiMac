/**
 * Vitest 全局前置：只做两件事。
 *
 * 1. 挂上 jest-dom 断言（toBeDisabled / toHaveTextContent 等），
 *    以 `/vitest` 子路径引入，这样类型增强也一并落到 vitest 的 Assertion 上。
 * 2. 每个用例后卸载组件树。jsdom 下 RTL 的自动 cleanup 依赖全局 afterEach，
 *    本项目的 vitest 没开 globals，必须显式注册，否则上一个用例的 DOM 会残留，
 *    出现"文本重复命中"这类假失败。
 */
import '@testing-library/jest-dom/vitest';
import { cleanup } from '@testing-library/react';
import { afterEach } from 'vitest';

afterEach(() => {
  cleanup();
});

// jsdom 没有实现 scrollIntoView：ChatView 在消息变化时会把底部锚点滚进可视区，
// 缺了它所有渲染外壳的用例都会在 effect 里抛 TypeError，看起来像组件坏了。
if (typeof Element !== 'undefined' && !Element.prototype.scrollIntoView) {
  Element.prototype.scrollIntoView = function scrollIntoView(): void {
    /* jsdom 无布局，滚动位置无意义，只需方法存在 */
  };
}
