// Exposes the subset of `window.__TAURI__.core.invoke` that the shared site scripts use, backed
// by WKScriptMessageHandlerWithReply: postMessage returns a promise settled by the shell with
// the command's JSON result. The shell checks the sender frame and origin again.
// `__ANIVOX_ORIGINS__` is replaced by the core with the trusted site origins.
(function () {
    if (window.top !== window || !__ANIVOX_ORIGINS__.includes(location.origin)) return;
    const handler = window.webkit?.messageHandlers?.anivox;
    if (!handler) return;
    const invoke = (cmd, args) =>
        handler.postMessage({ cmd: String(cmd), args: JSON.stringify(args ?? {}) })
            .then(raw => (raw === undefined || raw === null || raw === '' ? undefined : JSON.parse(raw)));
    Object.defineProperty(window, '__TAURI__', {
        value: Object.freeze({ core: Object.freeze({ invoke }) }),
        configurable: false,
    });
})();
