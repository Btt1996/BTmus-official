# BTmus cloud provider protocol

Ahmed's heavy work lives on **his** cloud, never inside BTmus. A cloud
provider is any small HTTP service Ahmed deploys and links into
Connect → Cloud providers. Demucs stem separation is only the example
that motivated this; the protocol is generic and nothing
Demucs-specific ships in the app. A tiny wrapper around any tool
(Demucs, a converter, an analyser) can implement this in an afternoon.

Base URL is whatever Ahmed pastes, e.g. `https://stems.example.com`
(a path is allowed: `https://example.com/btmus-cloud`). https is
strongly preferred; BTmus warns on plain http. If Ahmed saved a token,
every request carries `Authorization: Bearer <token>`.

## 1. Manifest (optional but recommended)

```
GET {base}/btmus/cloud-provider.json
```

```json
{
  "id": "ahmed-stems",
  "name": "My stems cloud",
  "capabilities": ["stems", "link"],
  "version": "1.0.0",
  "auth": "bearer",
  "supportsLink": true
}
```

- `capabilities`: job kinds the service accepts. Well-known values:
  `stems` (parts of a song), `generic` (any files back). Custom
  strings are allowed and shown as-is. Include `link` (or
  `"supportsLink": true`) when the service can fetch a song from a
  URL itself.
- `auth`: `"none"` or `"bearer"`.
- No manifest? BTmus still adds the provider with the name and
  capability Ahmed picked manually, and treats it as unable to fetch
  links (BTmus downloads the link on the phone, then uploads).

## 2. Create a job

File upload (library song, local file, or a link BTmus fetched):

```
POST {base}/jobs
Content-Type: multipart/form-data

capability=stems
filename=Song.m4a
title=Song
artist=Artist
file=@Song.m4a
```

Link (only sent when the manifest declares link support):

```
POST {base}/jobs
Content-Type: application/json

{"sourceUrl": "https://…", "capability": "stems",
 "title": "Song", "artist": "Artist"}
```

Answer `200`/`201`:

```json
{"jobId": "abc123"}
```

## 3. Poll the job

```
GET {base}/jobs/{jobId}
```

```json
{
  "state": "processing",
  "progress": 42,
  "message": "Separating vocals",
  "parts": []
}
```

- `state`: `queued` | `processing` | `ready` | `failed`
  (aliases `pending`, `running`, `done`, `error` are understood).
- `progress`: 0–100, optional. BTmus maps it into its staged bar:
  fetching link → sending → cloud working → receiving parts.
- `message`: shown to Ahmed as-is. On `failed`, this is the real
  error text he sees — make it human.
- When `ready`, `parts` lists every file to receive:

```json
{
  "state": "ready",
  "progress": 100,
  "parts": [
    {"name": "vocals", "url": "/jobs/abc123/parts/vocals.wav",
     "format": "wav", "size": 52428800},
    {"name": "drums", "url": "https://cdn.example.com/drums.wav",
     "format": "wav", "size": 52428800}
  ]
}
```

Part `url` may be relative (resolved against the base) or absolute.
BTmus downloads every part and imports it into the library as
`"<Song> — <part name>"`, album `"<Song> (parts)"`, artist and cover
inherited from the original. Re-running never duplicates a part
(SHA-256 dedup, plus per-job part tracking).

## 4. Cancel (optional)

```
DELETE {base}/jobs/{jobId}
```

Best effort: BTmus cancels locally regardless and ignores failures
here.

## Errors

Any non-2xx answer may carry `{"error": "human reason"}` or
`{"message": "…"}`; BTmus shows that text. `401`/`403` on the
manifest means the token was refused and is reported as such.

## What BTmus guarantees

- Only the song Ahmed picked is sent, only to the provider he added.
- The token lives in secure storage, never in backups or plain prefs,
  and is only sent to the provider's own host (part downloads from
  another host do not carry it).
- Jobs persist across app restarts and resume: polling if the cloud
  has the job, receiving the parts still missing. iOS may pause
  transfers while BTmus is backgrounded; the job keeps its real stage
  and continues on return — it is never faked as working.

## Example: a Demucs wrapper (later, on Ahmed's cloud)

A ~100-line FastAPI/Flask service: manifest with
`capabilities:["stems"]`, `POST /jobs` saves the upload and starts
`demucs` in a worker, `GET /jobs/{id}` reports progress and, when
done, the four stem files as parts. That service is Ahmed's to deploy
when he chooses; BTmus already knows how to talk to it.
