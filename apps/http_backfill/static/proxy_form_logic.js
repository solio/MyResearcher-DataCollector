// 出站配置表单的刷新判定：抽成纯函数，便于在 Node 里直接验证（不依赖浏览器）。
(function (root, factory) {
  if (typeof module === "object" && module.exports) { module.exports = factory(); }
  else { root.ProxyFormLogic = factory(); }
})(typeof self !== "undefined" ? self : this, function () {
  // 只比较会影响表单展示的字段；凭据不回填，也不进指纹。
  function fingerprint(settings) {
    const s = settings || {};
    return JSON.stringify([s.mode, s.endpoint, s.rotate_seconds, s.rotate_requests,
                           s.daily_limit, s.auto_recover, s.recovery_cooldown_seconds,
                           s.recovery_max_attempts, s.has_api_url]);
  }
  // 有未保存修改时一律不覆盖；配置没变时也不重填，避免面板跳动。
  function shouldReload(dirty, nextPrint, lastPrint) {
    return !dirty && nextPrint !== lastPrint;
  }
  // 显隐只在模式变化时才重算，其余情况保持原样。
  function modeChanged(mode, lastMode) {
    return mode !== lastMode;
  }
  return { fingerprint: fingerprint, shouldReload: shouldReload, modeChanged: modeChanged };
});
