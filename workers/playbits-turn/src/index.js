export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === "GET" && url.pathname === "/health") {
      return Response.json({ ok: true, service: "playbits-turn" });
    }

    if (request.method !== "POST" || url.pathname !== "/turn") {
      return Response.json({ error: "Not found" }, { status: 404 });
    }

    const ua = request.headers.get("User-Agent") || "";
    const client = request.headers.get("X-Playbits-Client") || "";
    if (!ua.startsWith("Playbits/") && client !== "playbits") {
      return Response.json({ error: "Forbidden" }, { status: 403 });
    }

    if (!env.CF_TURN_KEY_ID || !env.CF_TURN_API_TOKEN) {
      console.error(JSON.stringify({ event: "turn_config_missing" }));
      return Response.json({ error: "TURN service not configured" }, { status: 500 });
    }

    let ttl = 7200;
    try {
      const body = await request.json();
      if (typeof body?.ttl === "number" && Number.isFinite(body.ttl)) {
        ttl = Math.min(7200, Math.max(300, Math.floor(body.ttl)));
      }
    } catch {
      // Optional JSON body; default to 7200s
    }

    const upstream = await fetch(
      `https://rtc.live.cloudflare.com/v1/turn/keys/${env.CF_TURN_KEY_ID}/credentials/generate-ice-servers`,
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${env.CF_TURN_API_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ ttl }),
      }
    );

    if (!upstream.ok) {
      console.error(JSON.stringify({ event: "turn_mint_failed", status: upstream.status }));
      return Response.json(
        { error: `Upstream TURN error (${upstream.status})` },
        { status: 502, headers: { "Cache-Control": "no-store" } }
      );
    }

    const payload = await upstream.json();
    console.log(JSON.stringify({ event: "turn_minted", ttl }));

    return Response.json(payload, {
      status: 200,
      headers: { "Cache-Control": "no-store" },
    });
  },
};
