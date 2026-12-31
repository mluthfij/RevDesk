// RevDesk relay: a fixed wss:// address on workers.dev in front of the Mac's Quick Tunnel.
//
// A Quick Tunnel (trycloudflare.com) gets a new hostname every time RevDesk starts on the Mac, so the
// tablet's saved wss:// URL kept going stale. The Mac now registers each new hostname here
// (POST /_revdesk/register, Bearer REGISTER_TOKEN), and the tablet always connects to this Worker,
// which passes the WebSocket straight through to the current tunnel. RevDesk's own pairing
// (passphrase / remembered device key) still guards the session; the relay only routes.
//
// The hostname lives in one Durable Object, so a Mac restart is seen by the next connect at once
// (KV could serve the old hostname for up to a minute).

const QUICK_HOST = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.trycloudflare\.com$/;

export class Route {
  constructor(state) {
    this.state = state;
  }

  async fetch(request) {
    if (request.method === "PUT") {
      await this.state.storage.put("host", await request.text());
      return new Response(null, { status: 204 });
    }
    return new Response((await this.state.storage.get("host")) || "");
  }
}

function sameSecret(a, b) {
  const enc = new TextEncoder();
  const x = enc.encode(a);
  const y = enc.encode(b);
  if (x.length !== y.length) return false;
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x[i] ^ y[i];
  return diff === 0;
}

function text(status, body) {
  return new Response(body + "\n", { status, headers: { "content-type": "text/plain; charset=utf-8" } });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const route = env.ROUTE.get(env.ROUTE.idFromName("mac"));

    if (url.pathname === "/_revdesk/register" || url.pathname === "/_tabmon/register") {
      if (request.method !== "POST") return text(405, "POST only");
      const auth = request.headers.get("authorization") || "";
      if (!env.REGISTER_TOKEN || !sameSecret(auth, "Bearer " + env.REGISTER_TOKEN)) return text(401, "bad token");
      let host;
      try {
        host = String((await request.json()).host || "").toLowerCase();
      } catch {
        return text(400, "JSON body {\"host\": \"<name>.trycloudflare.com\"} expected");
      }
      if (!QUICK_HOST.test(host) || host === "api.trycloudflare.com") return text(400, "not a Quick Tunnel host");
      await route.fetch("https://route/", { method: "PUT", body: host });
      return text(200, "registered");
    }

    if (url.pathname === "/_revdesk/health" || url.pathname === "/_tabmon/health") {
      const host = await (await route.fetch("https://route/")).text();
      return text(200, host ? "ok: a tunnel is registered" : "ok: no tunnel registered yet");
    }

    if ((request.headers.get("upgrade") || "").toLowerCase() !== "websocket") {
      return text(426, "RevDesk relay: connect with the RevDesk app (wss://)");
    }
    const host = await (await route.fetch("https://route/")).text();
    if (!host) return text(503, "RevDesk on the Mac has not registered a tunnel yet");
    const target = new URL(request.url);
    target.protocol = "https:";
    target.hostname = host;
    target.port = "";
    return fetch(new Request(target.toString(), request));
  },
};
