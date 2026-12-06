# Cue server

The native apps can share a notebook using this optional Convex backend. Better Auth manages Apple and Google sign-in and revocable sessions. Sync sends note text, IDs, timestamps and deletions. With server transcription selected, the phone uploads audio to this backend. The server operator configures the speech and reasoning models.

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

For Google, create a **Web application** OAuth client for this server in Google Auth Platform. Register the exact HTTPS return URL `<CONVEX_SITE_URL>/api/auth/callback/google`. If your external consent screen is in Testing, add the accounts you want to try under Test users. Set `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in the Convex dashboard for this deployment. Keep the secret server-side. iOS, Android and Mac share that client and open the system browser. A short-lived, single-use code and PKCE verifier deliver the Cue session back to the initiating app.

For native Sign in with Apple on iPhone, enable the capability on your Apple team's App ID. Set `JOTRING_APPLE_BUNDLE_ID` on the deployment to the signed app's bundle ID. In the local iOS xcconfig, set `JOTRING_IOS_ENTITLEMENTS = iosApp/SocialSignIn.entitlements`, `JOTRING_APPLE_SIGN_IN = YES`, and your hosted `JOTRING_SERVER_URL`. Refresh the provisioning profile in Xcode. The native flow verifies Apple's signed ID token, including its audience and nonce. This flow needs no Apple web client secret. The iPhone offers Apple sign-in for the configured server origin. For macOS, enable Sign in with Apple on the Mac App ID under the same team and [group it with your iPhone primary App ID](https://developer.apple.com/help/account/capabilities/group-apps-for-sign-in-with-apple). In the same local xcconfig set `JOTRING_MAC_ENTITLEMENTS = Mac/SocialSignIn.entitlements` and `JOTRING_TEAM_ID` to the signing team. Set `JOTRING_APPLE_MAC_BUNDLE_ID` on Convex to that exact Mac bundle identifier. Both apps use the same Apple provider and verify the audience and nonce. Configure Google for Android. An existing user with only a password needs a verified provider linked to the same account before this change rolls out to keep access to that notebook.

## Account policy

New users can register through a configured provider. Better Auth applies a database-backed rate limiter and issues 30-day sessions. To close registration after enrolling your users, set `JOTRING_DISABLE_SIGNUP=true` on the deployment. Account recovery starts with the identity provider. Operators can read stored note text. Configure a model endpoint whose retention terms suit your users.

## Recall

Recall can return relevant passages from multiple notes for lists and follow-ups. A direct lookup returns the strongest passage. With a chat model configured, Recall can synthesize an answer and cite the notes it used. Full-text search works by itself. For English semantic search inside Convex, set the following deployment variable, then run the reindex command below once. The bundled [Potion encoder](recall/NOTICE.md) runs within a backend action and requires no external service or API key.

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
| `JOTRING_VISION_MODEL` | Optional image-capable model at the chat endpoint. Defaults to the chat model. |
| `JOTRING_CHAT_MODEL` | Chat model capable of returning JSON answers with source numbers. |
| `JOTRING_CHAT_KEY` | Optional bearer credential for the chat service. |

On a gateway-enabled Convex team, set `JOTRING_CHAT_URL=https://ai-gateway.convex.dev/v1` and `JOTRING_CHAT_MODEL=openai/gpt-4o-mini`. The action obtains a short-lived gateway credential. On the free plan, use a compatible inference endpoint and its server-side credential.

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

## Conversation, checklists and reminders

The configured chat model can answer general questions, search your notes, summarize a note, save a new note, and manage list items and timed reminders. Each account has one persistent conversation shared across devices. The backend stores the text of turns and their citations. It sends the current question, bounded recent conversation, relevant note excerpts or item details to the configured chat provider as needed. Historical answers remain in the conversation when a source note is edited later. A model outage returns a retryable error. Existing passage-based Recall remains available separately.

A new message uses up to eight prior turns, with up to 1,000 characters of each prior question and 1,200 characters of each answer. For date-based notebook recaps it reads up to twelve newest notes in the requested calendar window, with up to 1,400 characters per excerpt. The user's IANA time zone determines calendar dates and reminder times. A natural-language write is planned separately from answering with retrieved notes. The server checks the user's write intent independently and commits the turn and its changes in one transaction. An ambiguous reminder should prompt for clarification. A nonexistent or ambiguous local timestamp during a clock change needs a different time. The client schedules notifications on the user's device using the item's absolute due time; the backend persists reminder data.

Reminders and list items created from a ring capture link back to the original note. On an existing deployment, run `npx convex run chatStore:linkExistingCaptures '{}'` once after upgrading (add `--env-file .env.self-host` for Docker). The migration uses the item IDs saved with each capture and continues in batches.

Hosted speech accepts an authenticated WAV upload at `POST /v1/audio` (up to 16 MiB). Send `X-Jotring-Destination: text` for literal transcription or review. For a notebook recording send `notebook` plus `X-Jotring-Recording`, `X-Jotring-Recorded-At` (Unix milliseconds) and `X-Jotring-Timezone` (IANA). Cue forwards the audio to the speech service, normalizes whitespace and applies synced vocabulary. It stores the original note text and extracts requested actions using the recording’s local clock. Clients sending `Prefer: respond-async` receive the saved transcript while analysis runs. They can fetch the resulting actions and optional receipt through `/v1/notes/actions` with the recording ID and `receipt: true`. Other clients receive the inline receipt when available. Raw audio is not persisted by the Cue backend.

Calendar-capable phones send their installation UUID in `X-Cue-Calendar-Device` for notebook audio, or in `calendar_device` alongside `capture_zone` when syncing a transcript. A completed event plan is returned under `calendar` in `POST /v1/notes/actions`. The recording phone writes to its native calendar and acknowledges with `POST /v1/notes/calendar/saved` and `{id,device}`. The backend stores the requested event and its delivery status. Calendar access stays on the phone. Mobile Chat sends the same installation ID with `POST /v1/chat`. When the user supplies the missing details, the phone saves the planned event and acknowledges the turn through `POST /v1/chat/calendar/saved`. Chat history then shows the scheduled date and time.

Choose the speech service on the Convex deployment (or in your self-hosted deployment environment). Both phones use the same configuration. `JOTRING_CHAT_MODEL`, `JOTRING_CHAT_URL` and the chat credential configure calendar, reminder, and list reasoning independently of the speech service.

| `JOTRING_SPEECH_PROVIDER` | Speech configuration |
| --- | --- |
| `openai` (default) | OpenAI defaults to `gpt-transcribe`. Set `JOTRING_SPEECH_KEY` or reuse the chat key when both endpoints are OpenAI. For your own OpenAI-compatible speech server, set `JOTRING_SPEECH_URL` to its base URL and `JOTRING_SPEECH_MODEL` to its model name. Set its key if required. |
| `deepgram` | Set `DEEPGRAM_API_KEY`. Defaults to Nova-3 with English and smart formatting. |
| `assemblyai` | Set `ASSEMBLYAI_API_KEY`. Defaults to Universal-3.6 Pro through the synchronous API. |

`JOTRING_SPEECH_MODEL` overrides the selected speech service’s default. Update or unset that override when changing providers. Self-hosting both inference endpoints keeps speech and reasoning on infrastructure you control. Choosing a commercial provider sends the corresponding audio or text to that provider.

For text recognized elsewhere, a new notebook capture can include `capture_zone` on the sync change. A retry or subsequent edit never creates a second reminder. Existing entries, imports and keyboard dictation are synced without this field. Ordinary captures remain silent, and the optional `capture_replies` array on the sync response contains confirmations for completed actions or clarification questions. Scheduled jobs retry processing after transient failures.

State returns the latest 40 turns, all active items, and the latest 40 completed items. Each account supports up to 100 open items and a single message can request up to 16 operations. To create more items at capacity, complete or remove existing ones. The model can propose list changes for the user who made the request and the server validates all target IDs against that user's state.

## Native HTTP contract

All paths use one site origin. Send JSON with `Content-Type: application/json`. On authentication requests include the same site origin in the `Origin` header.

- On iPhone, submit the Apple ID token and nonce to `POST /api/auth/sign-in/social`. For Google, start at `GET /v1/login/google` and exchange the returned code and PKCE verifier at `POST /v1/login/exchange`. Store the signed `set-auth-token` response header in secure device storage and send it as `Authorization: Bearer <token>` on authenticated requests.
- `GET /api/auth/get-session` checks the session. `POST /api/auth/sign-out` with an empty JSON object revokes it. A 401 from a notebook operation requires signing in again.
- `POST /v1/sync` accepts `{cursor,changes}`. The first cursor is zero. Each change has `id`, `text`, `created_at`, `updated_at`, and `deleted`. Dates are integer Unix milliseconds. IDs can have up to 192 UTF-16 code units and text up to 32,768. A batch accepts up to 100 changes and 1 MiB of JSON. On 413, split the batch and retry from the original cursor.
- Sync returns `{cursor,changes,has_more}`. Results include the winner for every submitted ID and a page of newer records. Apply the result before saving the cursor and acknowledging the uploads. Pull with an empty batch while `has_more` is true. Keep cursors per origin and user ID. A 409 requires resuming from zero. Retried identical writes preserve the revision. Newer update timestamps win, then deletion, lexicographically greater text, then earlier creation. Deletion tombstones persist for offline clients.
- `POST /v1/recall` accepts `{query}` and returns `{answer,sources,mode}`. Each source has `id,text,created_at`. Mode is `model`, `extractive`, or `no_match`. Each account can issue 20 requests per minute. The answer is plain text.
- `POST /v1/chat` accepts `{id,query,timezone}` and returns `{answer,sources,mode}`. Generate a stable ID per outgoing message and reuse it if the network request needs a retry. The existing reply is returned for an identical replay. Reusing the ID with a different query returns 409. Simultaneous edits can also return a retryable 409. Queries have a 2,000-character limit. Unavailable inference returns 503 and leaves the message retryable. Chat, Recall and explicit summaries share the account's 20-request/minute allowance.
- `POST /v1/chat/state` with `{}` returns `{turns,items}`. Turns are in chronological order and contain `id,question,answer,sources,created_at`. Items contain `id,list,title,due_at,done`. Dates are Unix milliseconds, with null due dates for ordinary checklist items. Fetch state after a successful chat request to reconcile changes and notifications.
- Chat replies and turns in state include `item_changes`, an array of `{id,list,title,due_at,done,removed}`. Each is the snapshot at the time of the turn. A removal includes the last item values with `removed:true`. No-op edits, ordinary conversation, earlier turns without receipts, and note-only captures return an empty array. Retrying a message returns its original receipt even if somebody subsequently changed the item.
- `POST /v1/notes/actions` with `{id}` reads action items for one notebook note using its sync ID. `POST /v1/notes/actions/retry` with the same body queues a retry if extraction failed. Both return `{state,items}`. State is `none`, `pending`, `done` or `failed`. Missing, deleted and other-account notes return `none` and an empty array. Items have `id,list,title,due_at,done` and reflect the current checklist, including changes made on another device. A removed item disappears. A completed capture may have no items.
- Capture failures persist and appear immediately. The server schedules bounded retries after transient failures. A manual retry replaces the pending backoff job and can safely be repeated while processing. Editing an unresolved capture or deleting it cancels outstanding work for its original text. Opening a pending note created by an older deployment recovers a stranded job.
- `POST /v1/items/search` accepts `{query}` and returns up to 100 active-library matches by item title or list name, including completed items.
- `POST /v1/lists/manage` accepts `{name,action,newName?}`. Use `rename`, `archive` or `restore`. Archived lists appear in `archivedLists` in chat state.
- `POST /v1/notes/summary` accepts `{id,generate,text?}`. Reading returns the stored summary and its original text. Generating requires the current synced text. The note sync feed carries saved summaries across devices.
- `POST /v1/items/create` accepts `{id,title,list,due_at}` and returns `{item:{id,list,title,due_at,done}}`. This writes directly to the library without calling the model or adding a chat turn. Generate a stable request UUID for retries. The returned item ID identifies the item for updates. A different body for the same request ID returns 409. The list and title accept 80 and 240 characters, respectively. A due time is either null or a future Unix timestamp in milliseconds.
- `POST /v1/reminders/respond` accepts `{id,expectedDue,action}`. Use `done` to complete the reminder or `snooze` with `snoozeUntil` in Unix milliseconds. Only an open reminder matching the alert’s due time can change. A previously handled or superseded alert returns `{applied:false}`.
- `POST /v1/chat/item` accepts `{id,done}` and returns the updated item. An unavailable or unowned item returns 404. Reopening an item beyond capacity returns 409.
- `POST /v1/summary` accepts `{text}` (up to 32,768 characters) and returns `{summary}`. It summarizes the supplied text without changing the note or adding a turn.
- `GET /health` returns `{"ok":true}` when the HTTP routes are installed.

## Test

Run `npm run typecheck`. On a dedicated disposable loopback deployment, run `node tests/prepare.mjs` and then `npm test`. Both read the local administrator configuration from `.env.self-host` or the file named by `JOTRING_TEST_ENV`. Preparation deploys an internal Better Auth test fixture from a temporary copy of the project. The suite creates synthetic users and sessions there. With test Google credentials set on that deployment, run `node --test tests/native-login.mjs` for the browser handoff. It checks authentication and sign-out, cross-account access, multi-page sync, retries, loss of an edit to a newer one, deletion and sourced Recall.

For model integration tests, use a separate disposable **native loopback** deployment so its backend can reach a fixture on the same machine. Set both model URLs to `http://127.0.0.1:3377/v1`, set the model names to `test-embedding` and `test-chat`, export `JOTRING_TEST_ENV` pointing to its admin env file, run `node tests/prepare.mjs`, then run `JOTRING_TEST_SITE=http://127.0.0.1:3321 npm run test:models` using the test deployment's site port. The deterministic model fixture checks actual Convex vector indexing, semantic retrieval, citation validation and deletion. Model accuracy needs evaluation against the inference service you choose.

[Convex self-hosting](https://github.com/convex/convex-backend/tree/main/self-hosted) · [Better Auth bearer sessions](https://www.better-auth.com/docs/plugins/bearer)

Run `node --test tests/chat.mjs` against the same disposable model fixture deployment to exercise authenticated conversation state, grounded recaps, write authorization, idempotency, reminders and follow-ups.

Run `node --test tests/capture-actions.mjs` against the disposable model-test deployment to exercise failed inference, concurrent retries, invalidated work and per-note item ownership.

Saved window images use the authenticated `/v1/screenshot` route and private Convex storage. The server analyzes each new image and indexes its description alongside the note for Recall. Ring Recall and notebook Chat can request one closer look per answer when a retrieved screenshot is likely to contain a missing detail. Only that account’s chosen image and the focused question go to the vision provider for that request. If the detail is unreadable, the reply links to the capture. Configure an image-capable chat completions endpoint to enable this on a self-hosted deployment. A failed analysis retries automatically. After fixing the provider, an administrator can retry `screenshots:analyze` with the internal note ID and `attempt: 0`. Deleting the note removes the attachment and its description. Run `node --test tests/screenshots.mjs` on the disposable model test deployment to verify the full path.

## Ring firmware catalog

The catalog starts empty. Checking it requires no account and sends only the hardware revision. Both phones use their configured Cue server. A check only requests metadata. Confirming installation downloads the selected package and hands it to the ring SDK after verifying its SHA-256, hardware revision and reported version.

To publish a release, upload the **OTA JSON package** to Convex File Storage, calculate the SHA-256 of that exact file, and set the deployment environment variable `JOTRING_RING_RELEASES` to a JSON object keyed by hardware revision. For example, the entry for hardware 11.0 has the following shape. Replace all example values with the approved package’s metadata.

```json
{"11.0":{"version":"3.87","sha256":"<64 lowercase hex digits>","storageId":"<Convex storage ID>"}}
```

Only listed files are offered by this endpoint. Remove an entry to withdraw it. An old offer cannot fetch a withdrawn or superseded package. The normal OTA path requires a strictly newer reported version. Two different images identifying as 3.85 cannot update one another through this path. Leaving the variable unset or setting it to `{}` serves an empty catalog.
