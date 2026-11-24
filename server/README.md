# Jotring server

The native apps can share a notebook using this optional Convex backend. Better Auth manages Apple and Google sign-in and revocable sessions. Sync sends note text, IDs, timestamps and deletions. Original audio, pairing credentials, transcription keys and webhook secrets stay on the device.

## Self-host with Docker

Install Node.js 22 or newer, Docker with Compose v2, Bash and OpenSSL. From this directory run:

```sh
npm ci
npm run setup:self-host
curl http://127.0.0.1:3211/health
```

Setup starts a pinned Convex image, creates a deployment credential in the ignored `.env.self-host` file, sets a random Better Auth secret on the deployment and installs the functions. Running it again preserves the session secret. SQLite and search data live in the Compose volume. Back up the volume and credentials before upgrades. Use `npm run dev:local` to push local source edits to this deployment.

Use `http://127.0.0.1:3211` as the Mac app's server address. A phone needs a reachable HTTPS address. Set `CONVEX_SITE_ORIGIN=https://notes.your-domain.example` in the Compose environment or an ignored `.env` file, rerun setup, and configure a TLS reverse proxy on that host to forward the entire origin to loopback port 3211. Enter this same HTTPS origin on the phones. Port 3210 is the administrator/Convex endpoint. The example binds both ports to loopback.

## Convex Cloud

Create or select a Convex project you control. Deploy these same functions and component to it.

```sh
npm ci
npx convex dev --configure
```

For the selected development deployment run the command below **once** to set its session secret. Set a separate random `BETTER_AUTH_SECRET` on production using the dashboard or `npx convex env set --prod BETTER_AUTH_SECRET` with the secret on stdin. Preserve the secret across updates, then run `npm run deploy` for production.

```sh
openssl rand -base64 48 | npx convex env set BETTER_AUTH_SECRET
```

Clients take the HTTP actions URL from the chosen deployment, normally `https://<deployment>.convex.site`. Independent deployments have separate users, session secrets and notebooks.

To set the default sign-in server in your own builds, set `jotringServerUrl=https://your-deployment.convex.site` in the root `local.properties` for Android. For iOS and macOS add `JOTRING_SERVER_URL = https:/$()/your-deployment.convex.site` to `iosApp/Configuration/Signing.local.xcconfig`. The empty expansion keeps Xcode from treating the two slashes as a comment. Use the exact URL from your deployment, including its region when present.

## Apple and Google sign-in

For Google, create a **Web application** OAuth client for this server in Google Auth Platform. Register the exact HTTPS return URL `<CONVEX_SITE_URL>/api/auth/callback/google`. If your external consent screen is in Testing, add the accounts you want to try under Test users. Set `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in the Convex dashboard for this deployment. Keep the secret server-side. iOS, Android and Mac share that client and open the system browser. A short-lived, single-use code and PKCE verifier deliver the Jotring session back to the initiating app.

For native Sign in with Apple on iPhone, enable the capability on your Apple team's App ID. Set `JOTRING_APPLE_BUNDLE_ID` on the deployment to the signed app's bundle ID. In the local iOS xcconfig, set `JOTRING_IOS_ENTITLEMENTS = iosApp/SocialSignIn.entitlements`, `JOTRING_APPLE_SIGN_IN = YES`, and your hosted `JOTRING_SERVER_URL`. Refresh the provisioning profile in Xcode. The native flow verifies Apple's signed ID token, including its audience and nonce. This flow needs no Apple web client secret. The iPhone offers Apple sign-in for the configured server origin. Configure Google for Android and Mac. An existing user with only a password needs a verified provider linked to the same account before this change rolls out to keep access to that notebook.

## Account policy

New users can register through a configured provider. Better Auth applies a database-backed rate limiter and issues 30-day sessions. To close registration after enrolling your users, set `JOTRING_DISABLE_SIGNUP=true` on the deployment. Account recovery starts with the identity provider. Operators can read stored note text. Configure a model endpoint whose retention terms suit your users.

## Recall

Recall returns a passage from the matching note and keeps corrections alongside the original sentence. Full-text search works by itself. For English semantic search inside Convex, set the following deployment variable, then run the reindex command below once. The bundled [Potion encoder](recall/NOTICE.md) runs within a backend action and requires no external service or API key.

```sh
npx convex env set JOTRING_EMBED_MODEL jotring-potion-2m-int8-v1
```

For an external embedding service or synthesized answers, configure either or both integrations on the deployment. Each uses an OpenAI-compatible endpoint, including self-hosted servers that implement the same request and response formats.

| Setting | Purpose |
| --- | --- |
| `JOTRING_EMBED_URL` | Base URL such as `https://inference.example/v1`. The backend appends `/embeddings`. |
| `JOTRING_EMBED_MODEL` | Embedding model that returns 384 dimensions and accepts the `dimensions` argument. |
| `JOTRING_EMBED_KEY` | Optional bearer credential for the embedding service. |
| `JOTRING_CHAT_URL` | Base URL for `/chat/completions`. |
| `JOTRING_CHAT_MODEL` | Chat model capable of returning JSON answers with source numbers. |
| `JOTRING_CHAT_KEY` | Optional bearer credential for the chat service. |

Set deployment variables through the dashboard or `npx convex env set NAME --env-file .env.self-host` with the value on stdin. For Cloud, select the correct dev or production deployment instead of passing the self-host environment file. Model hosts must be reachable from the backend process. Inside Docker, loopback refers to the container itself.

External embedding sends up to 12,000 characters per changed note, plus each Recall query, to the embedding provider. Chat receives the query and up to five matching excerpts, each at most 4,000 characters. Retrieval is restricted by the authenticated account. Deleting a note clears its stored text and current embedding in one transaction. Retrieval can fall back to an excerpt during provider failures. Citations identify saved notes so users can check the answer.

After enabling embeddings on an existing database, changing embedding models, or repairing an outage, rebuild the index. This admin-only operation schedules all current notes for embedding and can incur provider charges.

```sh
npx convex run --env-file .env.self-host notes:reindex '{"paginationOpts":{"numItems":20,"cursor":null}}'
```

### Self-host the models too

The optional Compose service runs Ollama on the backend's Docker network without publishing an inference port. The example uses the 384-dimensional MiniLM encoder and Gemma 3 for synthesis. Review the model licenses and available memory before downloading. [MiniLM model](https://huggingface.co/sentence-transformers/all-MiniLM-L6-v2) · [Ollama Gemma 3](https://ollama.com/library/gemma3:4b) · [Ollama OpenAI-compatible API](https://docs.ollama.com/api/openai-compatibility)

```sh
docker compose --profile models up -d models
docker compose exec -T models ollama pull all-minilm:22m
docker compose exec -T models ollama pull gemma3:4b
npx convex env set JOTRING_EMBED_URL http://models:11434/v1 --env-file .env.self-host
npx convex env set JOTRING_EMBED_MODEL all-minilm:22m --env-file .env.self-host
npx convex env set JOTRING_CHAT_URL http://models:11434/v1 --env-file .env.self-host
npx convex env set JOTRING_CHAT_MODEL gemma3:4b --env-file .env.self-host
```

Verify embedding dimensions and chat generation from inside the backend container. Then run the reindex command above if you already have notes.

```sh
docker compose exec -T backend curl -fsS http://models:11434/v1/embeddings \
  -H 'Content-Type: application/json' -d '{"model":"all-minilm:22m","input":"hello","dimensions":384}' \
  | node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>console.log(JSON.parse(s).data[0].embedding.length))'
docker compose exec -T backend curl -fsS http://models:11434/v1/chat/completions \
  -H 'Content-Type: application/json' -d '{"model":"gemma3:4b","messages":[{"role":"user","content":"Reply with OK"}]}'
```

## Native HTTP contract

All paths use one site origin. Send JSON with `Content-Type: application/json`. On authentication requests include the same site origin in the `Origin` header.

- On iPhone, submit the Apple ID token and nonce to `POST /api/auth/sign-in/social`. For Google, start at `GET /v1/login/google` and exchange the returned code and PKCE verifier at `POST /v1/login/exchange`. Store the signed `set-auth-token` response header in secure device storage and send it as `Authorization: Bearer <token>` on authenticated requests.
- `GET /api/auth/get-session` checks the session. `POST /api/auth/sign-out` with an empty JSON object revokes it. A 401 from a notebook operation requires signing in again.
- `POST /v1/sync` accepts `{cursor,changes}`. The first cursor is zero. Each change has `id`, `text`, `created_at`, `updated_at`, and `deleted`. Dates are integer Unix milliseconds. IDs can have up to 192 UTF-16 code units and text up to 32,768. A batch accepts up to 100 changes and 1 MiB of JSON. On 413, split the batch and retry from the original cursor.
- Sync returns `{cursor,changes,has_more}`. Results include the winner for every submitted ID and a page of newer records. Apply the result before saving the cursor and acknowledging the uploads. Pull with an empty batch while `has_more` is true. Keep cursors per origin and user ID. A 409 requires resuming from zero. Retried identical writes preserve the revision. Newer update timestamps win, then deletion, lexicographically greater text, then earlier creation. Deletion tombstones persist for offline clients.
- `POST /v1/recall` accepts `{query}` and returns `{answer,sources,mode}`. Each source has `id,text,created_at`. Mode is `model`, `extractive`, or `no_match`. Each account can issue 20 requests per minute. The answer is plain text.
- `GET /health` returns `{"ok":true}` when the HTTP routes are installed.

## Test

Run `npm run typecheck`. On a dedicated disposable loopback deployment, run `node tests/prepare.mjs` and then `npm test`. Both read the local administrator configuration from `.env.self-host` or the file named by `JOTRING_TEST_ENV`. Preparation deploys an internal Better Auth test fixture from a temporary copy of the project. The suite creates synthetic users and sessions there. With test Google credentials set on that deployment, run `node --test tests/native-login.mjs` for the browser handoff. It checks authentication and sign-out, cross-account access, multi-page sync, retries, loss of an edit to a newer one, deletion and sourced Recall.

For model integration tests, use a separate disposable **native loopback** deployment so its backend can reach a fixture on the same machine. Set both model URLs to `http://127.0.0.1:3377/v1`, set the model names to `test-embedding` and `test-chat`, export `JOTRING_TEST_ENV` pointing to its admin env file, run `node tests/prepare.mjs`, then run `JOTRING_TEST_SITE=http://127.0.0.1:3321 npm run test:models` using the test deployment's site port. The deterministic model fixture checks actual Convex vector indexing, semantic retrieval, citation validation and deletion. Model accuracy needs evaluation against the inference service you choose.

[Convex self-hosting](https://github.com/convex/convex-backend/tree/main/self-hosted) · [Better Auth bearer sessions](https://www.better-auth.com/docs/plugins/bearer)
