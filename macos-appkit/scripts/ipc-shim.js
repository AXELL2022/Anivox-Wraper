// Exposes the subset of `window.__TAURI__.core.invoke` that inject-macos.js uses, backed by
// WKScriptMessageHandlerWithReply: postMessage returns a promise settled by the shell. The shell
// checks the sender frame and origin again.
(function () {
    if (window.top !== window || location.origin !== 'https://anivox.fun') return;
    const handler = window.webkit?.messageHandlers?.anivox;
    if (!handler) return;
    const invoke = (cmd, args) => handler.postMessage({ cmd: String(cmd), args: JSON.stringify(args ?? {}) });
    Object.defineProperty(window, '__TAURI__', {
        value: Object.freeze({ core: Object.freeze({ invoke }) }),
        configurable: false,
    });
    // Navigation lives in the window toolbar, so the page needs no floating buttons.
    Object.defineProperty(window, '__ANIVOX_NATIVE_TOOLBAR__', { value: true });
})();
