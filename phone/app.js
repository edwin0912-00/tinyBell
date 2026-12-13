// tinyBell phone UI. Token comes from the link fragment (#token=...).
// Scaffold: wires buttons to POST /cmd and polls GET /state. Server lands in Task 9.
const token = new URLSearchParams(location.hash.slice(1)).get("token") || "";
const api = (path, opts = {}) =>
  fetch(path, { ...opts, headers: { "X-TinyBell-Token": token, ...(opts.headers || {}) } });

async function send(command) {
  try {
    const r = await api("/cmd", { method: "POST", body: JSON.stringify(command) });
    render(await r.json());
  } catch (e) { log("error: " + e); }
}

function render(state) {
  const el = document.getElementById("state");
  if (!state) return;
  el.textContent = `${state.online ? "онлайн" : "офлайн"} · батарея ${state.battery < 0 ? "?" : state.battery + "%"}${state.locked ? " · блок" : ""}`;
}

function log(line) {
  const pre = document.getElementById("log");
  pre.textContent = `${new Date().toLocaleTimeString()} ${line}\n` + pre.textContent;
}

document.querySelectorAll("button[data-cmd]").forEach((b) =>
  b.addEventListener("click", () => {
    const k = b.dataset.cmd;
    if (k === "message") { const t = prompt("Текст на екран"); if (t) send({ message: { text: t } }); }
    else if (k === "lock") { const t = prompt("Текст блоку") || "Зупинись"; send({ lock: { text: t } }); }
    else if (k === "blockInternet") send({ blockInternet: { _0: true } });
    else send({ [k]: {} });
  })
);

document.getElementById("brightness").addEventListener("change", (e) =>
  send({ brightness: { _0: e.target.value / 100 } }));
document.getElementById("volume").addEventListener("change", (e) =>
  send({ volume: { _0: e.target.value / 100 } }));

async function poll() {
  try { render(await (await api("/state")).json()); } catch {}
}
setInterval(poll, 5000);
poll();

// --- Рація (walkie-talkie). Hold-to-talk. Control frames go to the relay via
// the phone server at /intercom; the server forwards to the home server (relay wiring
// in Task 9/10). Audio stream rides its own transport, verified on-device.
const ic = { call: document.getElementById("call"), ptt: document.getElementById("ptt"),
             hang: document.getElementById("hang"), state: document.getElementById("icstate") };
let icLive = false;

async function signal(frame) {
  try { await api("/intercom", { method: "POST", body: JSON.stringify(frame) }); }
  catch (e) { log("рація: " + e); }
}
function icShow(live) {
  icLive = live;
  ic.call.hidden = live; ic.ptt.hidden = !live; ic.hang.hidden = !live;
  ic.state.textContent = live ? "на зв'язку" : "";
}
ic.call.addEventListener("click", () => { signal({ request: { from: "parent" } }); icShow(true); });
ic.hang.addEventListener("click", () => { signal({ hangUp: {} }); icShow(false); });
// Press opens the mic, release closes it - never latched on.
const down = (e) => { e.preventDefault(); if (icLive) { ic.ptt.classList.add("on"); signal({ talk: { _0: true } }); } };
const up = (e) => { e.preventDefault(); if (icLive) { ic.ptt.classList.remove("on"); signal({ talk: { _0: false } }); } };
ic.ptt.addEventListener("pointerdown", down);
ic.ptt.addEventListener("pointerup", up);
ic.ptt.addEventListener("pointercancel", up);
ic.ptt.addEventListener("pointerleave", up);
