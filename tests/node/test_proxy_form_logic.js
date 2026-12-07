// 出站表单刷新的三条规则。跑法：node tests/node/test_proxy_form_logic.js
const assert = require("assert");
const L = require("../../apps/http_backfill/static/proxy_form_logic.js");
let n = 0;
const t = (name, fn) => { fn(); n += 1; console.log("PASS", name); };

t("有未保存修改时不覆盖表单（不会把输入冲掉）", () => {
  assert.strictEqual(L.shouldReload(true, "new", "old"), false);
});
t("配置没变时不重填（面板不跳动）", () => {
  assert.strictEqual(L.shouldReload(false, "same", "same"), false);
});
t("外部配置变了且本地无修改时重填（保存一次就能看到）", () => {
  assert.strictEqual(L.shouldReload(false, "new", "old"), true);
});
t("指纹随模式变化", () => {
  assert.notStrictEqual(L.fingerprint({ mode: "direct" }), L.fingerprint({ mode: "dynamic" }));
});
t("指纹不受凭据影响（不回填密码）", () => {
  assert.strictEqual(L.fingerprint({ mode: "direct", username: "a" }),
                     L.fingerprint({ mode: "direct", username: "b" }));
});
t("模式不变时不重算显隐", () => {
  assert.strictEqual(L.modeChanged("dynamic", "dynamic"), false);
  assert.strictEqual(L.modeChanged("dynamic", "direct"), true);
});
console.log(`\n${n} passed`);
