// 家事合作任務板｜推播通知 Edge Function（名稱：chores-push）
// 由資料庫觸發（pg_net）呼叫：有人被指派家事、感謝留言板有新留言時，送 Web Push 到已開啟通知的手機。
// 需要的 Secrets（在 Supabase → Edge Functions → Secrets 設定，不要寫進程式碼）：
//   VAPID_PRIVATE_KEY、PUSH_SECRET（和資料庫 push_config 的 secret 相同）；VAPID_PUBLIC_KEY 可留著（公鑰已內建，只用來檢查）
// 這支 function 不用 service_role，也不碰資料表；送完把結果回報給 chores_push_result（用 PUSH_SECRET 驗證）。
// 「Verify JWT / Enforce JWT verification」請關閉（呼叫端用 x-push-secret 驗證）。

const SB_URL = (globalThis.Deno && Deno.env.get("SUPABASE_URL")) || "https://ysfvsqssgwcbdttglldr.supabase.co";
const SB_KEY = "sb_publishable_-FU2pZZVBPZlrT8gwsp1tw_qbZM1cLE"; // 公開金鑰，只用來呼叫 chores_push_result
const SUBJECT = "https://ciaociao-tizu.github.io/chores/";
const VAPID_PUB = "BL2Z4d1vzAFIrS-G-xXlAPtdRzJNiEvv8pXn8i9zKsCfXyFegQP_EKQbfK7myPBYkCq98KyJtZADS1iltS0aFiA"; // 公鑰（公開的，和網頁訂閱用的同一把）
const env = (k) => String((globalThis.Deno ? Deno.env.get(k) : globalThis.process && process.env[k]) || "").trim();

const te = new TextEncoder();
const b64e = (b) => { let s = ""; const u = new Uint8Array(b); for (let i = 0; i < u.length; i++) s += String.fromCharCode(u[i]); return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""); };
const b64d = (s) => { s = String(s).replace(/-/g, "+").replace(/_/g, "/"); while (s.length % 4) s += "="; return Uint8Array.from(atob(s), (c) => c.charCodeAt(0)); };
const cat = (...a) => { const o = new Uint8Array(a.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of a) { o.set(x, i); i += x.length; } return o; };
async function hmac(key, data) {
  const k = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, data));
}

/* RFC 8291 / 8188：aes128gcm 加密 */
export async function encryptPush(p256dh, auth, text) {
  const ua = b64d(p256dh), au = b64d(auth);
  const eph = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
  const asPub = new Uint8Array(await crypto.subtle.exportKey("raw", eph.publicKey));
  const uaKey = await crypto.subtle.importKey("raw", ua, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: uaKey }, eph.privateKey, 256));
  const ikm = await hmac(await hmac(au, shared), cat(te.encode("WebPush: info\0"), ua, asPub, new Uint8Array([1])));
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const prk = await hmac(salt, ikm);
  const cek = (await hmac(prk, cat(te.encode("Content-Encoding: aes128gcm\0"), new Uint8Array([1])))).slice(0, 16);
  const nonce = (await hmac(prk, cat(te.encode("Content-Encoding: nonce\0"), new Uint8Array([1])))).slice(0, 12);
  const key = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, cat(te.encode(text), new Uint8Array([2]))));
  return cat(salt, new Uint8Array([0, 0, 16, 0]), new Uint8Array([65]), asPub, ct);
}

/* RFC 8292：VAPID */
export async function vapidAuth(endpoint, pub, priv) {
  const p = b64d(pub);
  const k = await crypto.subtle.importKey("jwk", { kty: "EC", crv: "P-256", d: priv, x: b64e(p.slice(1, 33)), y: b64e(p.slice(33, 65)), ext: true },
    { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const h = b64e(te.encode(JSON.stringify({ typ: "JWT", alg: "ES256" })));
  const c = b64e(te.encode(JSON.stringify({ aud: new URL(endpoint).origin, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: SUBJECT })));
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, k, te.encode(h + "." + c)));
  return "vapid t=" + h + "." + c + "." + b64e(sig) + ", k=" + pub;
}

/* 通知文字：中文或英文（跟著那支手機的語言）。內建家事和預設成員有英文對照，其他照原文 */
const EN = {
  "媽媽": "Mom",
  "爸爸": "Dad",
  "洗碗": "Wash the dishes",
  "洗流理台": "Clean the kitchen counter",
  "沒用到的保鮮盒收抽屜": "Put unused food boxes in the drawer",
  "清冰箱過期食品": "Throw out old food in the fridge",
  "抽油煙機濾網清洗": "Wash the range hood filter",
  "地板掃拖": "Sweep and mop the floor",
  "沙發枕頭玩具歸位": "Put sofa pillows and toys back",
  "清貓沙": "Clean the cat litter",
  "書桌雜物清除": "Clear the desk",
  "沙發枕頭消毒": "Sanitize sofa pillows",
  "檯面、跳台、電視框、窗台灰塵": "Dust counters, cat tower, TV frame and windowsills",
  "玻璃、門片紗網擦拭": "Wipe glass, doors and screens",
  "書包和聯絡簿檢查": "Check school bags and notebooks",
  "刷馬桶": "Scrub the toilet",
  "鏡子水垢、洗手台": "Clean the mirror and sink",
  "濕區地板刷洗": "Scrub the shower floor",
  "替換浴巾": "Change the bath towels",
  "地板防滑保養液": "Apply anti-slip floor treatment",
  "折衣服檯面維持整齊": "Keep the folding table tidy",
  "放書區維持整齊": "Keep the book area tidy",
  "地板推放雜物、玩具歸位": "Pick up things and toys from the floor",
  "小床下吸拖": "Vacuum and mop under the small bed",
  "床墊吸塵蟎": "Vacuum the mattress for dust mites",
  "床頭櫃垃圾清除": "Clear trash from the bedside table",
  "地板清潔": "Clean the floor",
  "檯面灰塵擦拭": "Dust the counter",
  "澆花": "Water the plants",
  "窗台細利康霉斑": "Remove mold on the windowsill silicone",
  "洗衣服晾衣服": "Wash and hang the laundry",
  "摺衣服收衣櫃": "Fold clothes and put them away",
  "回收物管理整齊": "Keep the recycling tidy",
  "洗衣機集塵盒": "Clean the washing machine lint filter",
  "後陽臺地板沖洗": "Wash the back balcony floor",
  "循環扇拆洗": "Take apart and wash the fan",
  "擦檯面灰塵、物品擺放整齊": "Dust the counter and tidy things",
  "檢查日用品庫存": "Check household supplies",
  "買菜補食材": "Buy groceries",
  "外套區整理": "Tidy the coat area",
  "冷氣、暖風機濾網清洗": "Wash the air conditioner and heater filters",
  "冰箱後面與底下": "Behind and under the fridge",
  "冰箱": "Fridge",
  "櫥櫃內雜物移出擦拭": "Empty and wipe the cabinets",
  "沙發底下與櫃子後面": "Under the sofa and behind cabinets",
  "櫃子上面灰塵": "Dust on top of cabinets",
  "窗溝與紗窗": "Window tracks and screens",
  "清理客廳抽屜": "Clean out living room drawers",
  "排油煙機裡面": "Inside the range hood",
  "冷氣出風口與濾網深處": "Air conditioner vents and filters",
  "床底下": "Under the bed",
  "門框與櫃門上面": "Tops of door frames and cabinet doors",
  "牆角天花板蜘蛛網": "Cobwebs in corners and ceiling",
  "鞋櫃深處": "Deep inside the shoe cabinet",
  "窗簾拆洗": "Take down and wash curtains",
  "清潔劑補貨": "Restock cleaning supplies"
};
const en = (s) => EN[s] || s;
const cut = (s, n) => { const a = Array.from(String(s || "")); return a.length > n ? a.slice(0, n).join("") + "…" : a.join(""); };
export function compose(p, s) {
  const E = s.lang === "en";
  if (p.kind === "assign") {
    const t = (p.titles || []).map((x) => (E ? en(x) : x)), more = p.count > t.length ? (E ? "…" : "⋯") : "";
    const from = E ? en(p.from) : p.from;
    const body = p.count > 1
      ? (E ? from + " assigned you " + p.count + " chores: " + t.join(", ") + more : from + "派給你 " + p.count + " 項：" + t.join("、") + more)
      : (E ? from + " assigned you: " + t[0] : from + "派給你：" + t[0]);
    return { title: E ? "Chore Board" : "家事合作版", body, url: "./#mine", tag: "assign-" + Date.now() };
  }
  const from = E ? en(p.from) : p.from, toMe = s.member_key === p.to_key, toName = E ? en(p.to_name) : p.to_name, m = cut(p.message, 60);
  const body = toMe ? (E ? from + " left you a note: " + m : from + "留言給你：" + m)
    : (E ? from + " left a note for " + toName + ": " + m : from + "留言給" + toName + "：" + m);
  return { title: E ? "Chore Board" : "家事合作版", body, url: "./#thanks", tag: "thanks-" + Date.now() };
}

export async function sendOne(s, msg, pub, priv) {
  const body = await encryptPush(s.p256dh, s.auth, JSON.stringify(msg));
  const r = await fetch(s.endpoint, {
    method: "POST",
    headers: { Authorization: await vapidAuth(s.endpoint, pub, priv), "Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", TTL: "86400", Urgency: "normal" },
    body,
  });
  try { await r.arrayBuffer(); } catch (e) {}
  return r.status;
}

/* 自我檢查：GET 並帶 x-push-secret，回報金鑰是否對得起來（不會回傳金鑰本身） */
export async function selfCheck() {
  const priv = env("VAPID_PRIVATE_KEY"); let ok = false, error = "";
  try {
    const t = (await vapidAuth("https://fcm.googleapis.com/check", VAPID_PUB, priv)).match(/t=([^,]+)/)[1].split(".");
    const pk = await crypto.subtle.importKey("raw", b64d(VAPID_PUB), { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, pk, b64d(t[2]), te.encode(t[0] + "." + t[1]));
  } catch (e) { error = String((e && e.message) || e).slice(0, 120); }
  return { version: 2, public_secret_matches: env("VAPID_PUBLIC_KEY") === VAPID_PUB, public_secret_len: env("VAPID_PUBLIC_KEY").length,
           private_len: priv.length, private_matches_public: ok, error };
}

export async function handler(req) {
  const secret = env("PUSH_SECRET"), pub = VAPID_PUB, priv = env("VAPID_PRIVATE_KEY");
  if (req.method === "GET" && secret && req.headers.get("x-push-secret") === secret) return new Response(JSON.stringify(await selfCheck()), { headers: { "Content-Type": "application/json" } });
  if (req.method !== "POST") return new Response("ok");
  if (!secret || req.headers.get("x-push-secret") !== secret) return new Response("forbidden", { status: 403 });
  if (!priv) return new Response("missing vapid private key", { status: 500 });
  let p; try { p = await req.json(); } catch (e) { return new Response("bad json", { status: 400 }); }
  const to = Array.isArray(p.to) ? p.to.slice(0, 50) : [];
  const results = await Promise.all(to.map(async (s) => {
    let status = 0;
    try { status = await sendOne(s, compose(p, s), pub, priv); } catch (e) { status = 0; }
    return { endpoint: s.endpoint, status };
  }));
  if (results.length) {
    try {
      await fetch((env("RESULT_URL") || SB_URL + "/rest/v1/rpc/chores_push_result"), {
        method: "POST", headers: { apikey: SB_KEY, "Content-Type": "application/json" },
        body: JSON.stringify({ p_secret: secret, p_results: results }),
      });
    } catch (e) {}
  }
  return new Response(JSON.stringify({ sent: results.length, statuses: results.map((r) => r.status) }), { headers: { "Content-Type": "application/json" } });
}

if (globalThis.Deno && Deno.serve) Deno.serve(handler);
