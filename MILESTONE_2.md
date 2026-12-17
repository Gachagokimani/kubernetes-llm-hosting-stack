# ILA Milestone 2 — owner operations and Google Calendar

This is an upgrade of the existing live lean release, not a fresh install. It preserves the existing profile claim. The booking provider remains disconnected until you deliberately link it.

## First-time configuration

1. Open Killercoda Traffic for port 30882. Copy the HTTPS origin without the trailing slash or path.
2. Select/create a Google Cloud project. Enable **Google Calendar API**. Configure OAuth consent (external testing is sufficient for the lab; add your actual Google account as a test user). Create **OAuth client ID → Web application**. Add the exact redirect URI printed by the deployment: `https://YOUR-KILLERCODA-HOST/api/booking/google/callback`.
3. For PIN + email OTP, enable Google 2-Step Verification and create a Gmail App Password at https://myaccount.google.com/apppasswords if your account permits it. Use that password, not your regular Google password.
4. The one-shot script prompts privately for PIN, email app password, Google web client ID and secret. Google OAuth inputs may be left blank until available. An empty SMTP credential disables owner authentication; it never bypasses OTP.
5. To add or revise Google credentials later: `bash deploy-ila.sh --configure-google`. To set SMTP/PIN later: `bash deploy-ila.sh --configure-admin`. To update a changed Killercoda HTTPS origin use `--configure-origin` and update the authorized redirect in Google Cloud.
6. Visit `/admin`, enter PIN and emailed six-digit code, press **Link Google Calendar**, authorize your actual Google account, then check public available dates. Confirm a test booking and cancel it. Read-only connection status says a token is stored; successful public free/busy confirms active access.
7. Defaults: Nairobi time, daily 09:00–17:00, half-hour sessions, 30-minute advance notice, 14 days, primary calendar only. Google events must be marked busy to block time. Adjust policy by changing the corresponding `ila-ops-config` ConfigMap values, then restart the booking and gateway deployments. An external edit can race the free/busy check, despite the service serializing its own bookings. Testing-mode grants may expire; reconnect when necessary.

## Terminal verification (no secret output)

```bash
kubectl get nodes -o wide
kubectl -n ai-stack get deploy,pods,svc,pvc -o wide
kubectl -n ai-stack get endpointslices
kubectl -n ai-stack top pods || true
kubectl top nodes || true
kubectl -n ai-stack exec deploy/rag-frontend -- python -c 'import pathlib; print([(str(p),p.stat().st_size) for d in ("/data","/ops") for p in pathlib.Path(d).glob("*") if p.is_file()])'
kubectl -n ai-stack logs deploy/rag-frontend --since=30m | grep '"event":"ila.engagement"' || true
kubectl -n ai-stack logs -f deploy/rag-frontend | grep --line-buffered '"event":"ila.engagement"'
```

The terminal and protected owner UI display pseudonymous engagement metadata, not chat text. Only completed chat responses are recorded. The resource tab shows real usage only if the Metrics API exists. Local-path PVC claims persist across pod replacement on the same lab storage, not across destruction of the Killercoda environment.

## Release gate

- Gateway: health, correct Helm definition, Safaricom profile response, CV PDF and anonymous admin rejection. The installer executes these checks.
- Booking: SDK init compiles actual .NET source and runtime must become Ready. Manual OAuth and invitation confirmation remain required.
- Owner: privately test actual email delivery and expiry, check charts and sign out.
- Outlook and downloadable engagement PDF are required subsequent milestones, not implemented here.
- Never commit PAT, PIN, OTP, Gmail or OAuth credentials. Keep the generated internal/audit secrets stable; destroying them invalidates encrypted tokens/session identities.
