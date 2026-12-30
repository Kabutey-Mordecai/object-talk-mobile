/**
 * Free-tier Cloudflare Worker proxy for Object Talk TTS (100,000 req/day free).
 * Keeps KHAYA_API_KEY and YARNGPT_API_KEY off the public Google Play APK/AAB.
 *
 * Secrets (set via `npx wrangler secret put`):
 *   - KHAYA_API_KEY
 *   - YARNGPT_API_KEY
 *   - APP_TOKEN (optional shared client header `X-App-Token`)
 */
export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204 });
    }

    // Optional shared app token check
    if (env.APP_TOKEN) {
      const provided = request.headers.get('X-App-Token') || '';
      if (provided !== env.APP_TOKEN) {
        return new Response('Unauthorized', { status: 401 });
      }
    }

    // 1. Khaya AI TTS proxy: POST /khaya/tts
    if (request.method === 'POST' && url.pathname === '/khaya/tts') {
      if (!env.KHAYA_API_KEY) {
        return new Response('KHAYA_API_KEY not configured', { status: 503 });
      }
      const body = await request.text();
      if (body.length > 2048) {
        return new Response('Payload too large', { status: 413 });
      }
      const upstream = await fetch('https://api.khaya.ai/tts/v1/synthesize', {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${env.KHAYA_API_KEY}`,
          'Content-Type': 'application/json',
        },
        body,
      });
      return new Response(upstream.body, {
        status: upstream.status,
        headers: {
          'Content-Type': upstream.headers.get('Content-Type') || 'audio/wav',
        },
      });
    }

    // 2. YarnGPT submit proxy: POST /yarngpt/tts
    if (request.method === 'POST' && url.pathname === '/yarngpt/tts') {
      if (!env.YARNGPT_API_KEY) {
        return new Response('YARNGPT_API_KEY not configured', { status: 503 });
      }
      const body = await request.text();
      if (body.length > 2048) {
        return new Response('Payload too large', { status: 413 });
      }
      const idemKey = request.headers.get('Idempotency-Key') || `ot-${Date.now()}`;
      const upstream = await fetch('https://api.yarngpt.ai/api/v1/tts', {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${env.YARNGPT_API_KEY}`,
          'Content-Type': 'application/json',
          'Idempotency-Key': idemKey,
        },
        body,
      });
      return new Response(upstream.body, {
        status: upstream.status,
        headers: { 'Content-Type': 'application/json' },
      });
    }

    // 3. YarnGPT status poll proxy: GET /yarngpt/status/:jobId
    if (request.method === 'GET' && url.pathname.startsWith('/yarngpt/status/')) {
      if (!env.YARNGPT_API_KEY) {
        return new Response('YARNGPT_API_KEY not configured', { status: 503 });
      }
      const jobId = url.pathname.slice('/yarngpt/status/'.length).replace(/[^a-zA-Z0-9_-]/g, '');
      if (!jobId) {
        return new Response('Invalid jobId', { status: 400 });
      }
      const upstream = await fetch(`https://api.yarngpt.ai/api/v1/status/${jobId}`, {
        method: 'GET',
        headers: {
          Authorization: `Bearer ${env.YARNGPT_API_KEY}`,
        },
      });
      return new Response(upstream.body, {
        status: upstream.status,
        headers: { 'Content-Type': 'application/json' },
      });
    }

    return new Response('Object Talk TTS Proxy OK', { status: 200 });
  },
};
