# Object Talk — Free Cloudflare Worker TTS Proxy

Keeps `KHAYA_API_KEY` and `YARNGPT_API_KEY` off your public Google Play APK/AAB using Cloudflare's free tier (**100,000 requests/day free**).

## 1. Deploy in 4 Commands

```powershell
cd cloudflare-worker
npx wrangler login
npx wrangler secret put KHAYA_API_KEY
npx wrangler secret put YARNGPT_API_KEY
npx wrangler secret put APP_TOKEN   # pick any random string, e.g. ot-prod-2026-xyz
npx wrangler deploy
```

Copy the deployed URL printed at the end (e.g. `https://object-talk-tts-proxy.<your-subdomain>.workers.dev`).

## 2. Build Your Public Play Store Bundle (Zero API Keys Inside!)

```powershell
flutter build appbundle --release `
  --dart-define=TTS_PROXY_URL=https://object-talk-tts-proxy.<your-subdomain>.workers.dev `
  --dart-define=TTS_PROXY_TOKEN=ot-prod-2026-xyz
```

## 3. Rotate Your Old Local Keys
After switching to the proxy, regenerate your Khaya AI and YarnGPT API keys in their dashboards and update them via `npx wrangler secret put`.
