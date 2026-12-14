# Solanum themes service

The marketplace behind Solanum's Extensions › Themes: a Cloudflare Worker with a D1 database (the list, likes,
installs, reports, bans) and an R2 bucket (theme files and pictures). People sign in with GitHub from the app,
upload a theme file (`.solanumtheme`), and it waits in a review queue at `/admin` (behind Cloudflare Access) until you
approve it. Nothing uploaded is served before that.

Until it's deployed and the app knows its address, Solanum reads the old GitHub repository
(sacaarjain/solanum-themes) as before, so nothing breaks in the meantime.

## What it does to keep abuse out

Solanum is open source, so the app holds no secret: every rule is here, on the server.

- **Uploads are never public until approved.** They land under `pending/` in R2, which no route serves except the
  admin page; approving copies them to `public/`.
- **Pending uploads expire after 14 days**: an R2 lifecycle rule deletes `pending/` objects (step 4), and the nightly
  cron marks the rows expired and deletes the files too, in case the rule is missing.
- **Strict checks on every file**: a zip with only `theme.json` and the pictures it names; the theme JSON against a
  fixed list of keys (anything unknown is refused) with length limits and color formats; pictures must be real PNG or
  JPEG by their bytes, at most 8192 px a side; at most 3 pictures and 5 MB; no folders, hidden names, encryption or
  zip64; sizes checked before unpacking, and unpacking stops at the declared size (zip bombs go nowhere). The same
  rules as the app's (`Sources/Core/ThemePackFile.swift`).
- **Rate limits**: 5 uploads an hour and 20 a day for each GitHub account and for each address (configurable in
  `wrangler.toml`), 10 reports a day each; GitHub accounts younger than 7 days can't upload.
- **A cap on the queue**: while 300 themes or 500 MB wait for review, uploads are refused.
- **Bans**: a banned GitHub account can't sign in or upload; banning rejects what it has waiting and, if you choose,
  takes down what it has in the marketplace.
- **Likes**: one per GitHub account. **Installs**: counted once a day per theme for each address, kept only as a
  keyed hash (never the address itself).
- **Sessions**: the GitHub token is checked once with GitHub's `/user` and thrown away; the app gets this service's
  own session (GitHub id and login, signed with `SESSION_SECRET`, 90 days).
- **The admin page** checks the `Cf-Access-Jwt-Assertion` header against your Access team's public keys and your
  application's audience tag on every request (not just the path), and changes need a header a cross-site form
  can't send.

## Free tier

It fits Cloudflare's free plan with room to spare: Workers (100,000 requests a day), D1 (5 GB, 5 million rows read
and 100,000 written a day), R2 (10 GB stored, 1 million writes and 10 million reads a month, no charge for traffic),
Cron Triggers, and Cloudflare Access (free for up to 50 people). Opening the marketplace is one request (and one
read of the list); each install is one file read and two small writes.

## Deploying, step by step

You need a Cloudflare account and Node 22.18 or later. From this folder:

```sh
npm install
npx wrangler login
```

### 1. A GitHub OAuth app (for signing in)

GitHub › Settings › Developer settings › OAuth Apps › **New OAuth App**:

- Application name: *Solanum Themes*; Homepage URL: your service's address (or the repository's).
- Authorization callback URL: anything (the device flow doesn't use it), e.g. the homepage URL.
- After creating it, tick **Enable Device Flow** and save.

Copy its **Client ID** into `GITHUB_CLIENT_ID` in `wrangler.toml`. It's public; you don't need a client secret.

### 2. The database

```sh
npx wrangler d1 create solanum-themes
```

Put the `database_id` it prints into `wrangler.toml`, then create the tables:

```sh
npm run db:remote      # wrangler d1 migrations apply solanum-themes --remote
```

### 3. The bucket

```sh
npx wrangler r2 bucket create solanum-themes
```

The bucket stays private (don't connect a public r2.dev address or a custom domain to it): the Worker serves
approved files itself.

### 4. Pending uploads expire after 14 days

```sh
npx wrangler r2 bucket lifecycle add solanum-themes expire-pending pending/ --expire-days 14
```

(Or in the dashboard: R2 › solanum-themes › Settings › Object lifecycle rules › Add rule, prefix `pending/`, delete
after 14 days.) The nightly cron does the same, as a fallback.

### 5. The session secret

```sh
openssl rand -base64 48 | npx wrangler secret put SESSION_SECRET
```

Changing it later signs everyone out (and resets which addresses have counted an install today).

### 6. Deploy

```sh
npm run deploy
```

It prints the address, e.g. `https://solanum-themes.<you>.workers.dev`. Check it: `curl <address>/api/config`
should show your client id.

A custom domain is optional (Workers › solanum-themes › Settings › Domains & Routes › Add › Custom domain, e.g.
`themes.solanum.app`); if you add one, use it below.

### 7. Cloudflare Access for /admin

Zero Trust › Access › Applications › **Add an application** › Self-hosted:

- Application domain: your service's address, path `admin` (it covers `/admin/*` too).
- Add a policy: Allow, Include › Emails › your email (and any other reviewers).
- Save, then open the application's **Overview** and copy its **Application Audience (AUD) Tag**.

Put the AUD tag in `ACCESS_AUD` and your team's domain (Zero Trust › Settings › Custom Pages, e.g.
`yourteam.cloudflareaccess.com`) in `ACCESS_TEAM_DOMAIN` in `wrangler.toml`, then `npm run deploy` again. Without
both, `/admin` refuses everyone.

### 8. Bring in the themes from GitHub

```sh
node scripts/import-github.ts            # packs and checks them into import-out/, and shows what it will run
node scripts/import-github.ts --remote   # puts them in the marketplace, approved
```

Themes that break a rule are listed and left out. It's safe to run again.

### 9. Point Solanum at it

In `Sources/Core/ThemeService.swift`, set `defaultURL` to the service's address and build. Until then, anyone can
try it with a line `themes-service = https://…` in Solanum's config file (`~/.config/solanum/config` on the Mac, the
same file Settings writes on Windows), or `SOLANUM_THEMES_SERVICE=https://…` in the environment. The app then:

- lists themes from the service, with likes and install counts, and Report;
- publishes from Settings › Themes › Share Theme… › Publish to Marketplace…, after signing in with GitHub;
- makes links that work on the web too: `https://<address>/t#…` opens Solanum (the `/t` page).

## Reviewing

Open `https://<address>/admin`. Each waiting theme shows its colors and pictures: **Approve** puts it in the
marketplace (or, for an update to a theme its owner already has there, replaces that one), **Reject** deletes it,
**Ban** stops its owner. Reported themes are listed below with the reasons given: **Take Down** or **Dismiss
Reports**.

## Developing

```sh
npm test                                   # vitest, in the Workers runtime, with local D1 and R2
npm run typecheck
npm run db:local && npx wrangler dev --var SESSION_SECRET:dev-secret
node scripts/import-github.ts --local      # some themes for the local copy
SOLANUM_THEMES_SERVICE=http://localhost:8787 <Solanum>   # the app against it
```

## The API

| Method and path | Who | What |
| --- | --- | --- |
| `GET /api/config` | anyone | `{ github_client_id }` |
| `POST /api/session` `{ github_token }` | anyone | checks it with GitHub; `{ token, login }` |
| `GET /api/themes?q=` | anyone | approved themes, most liked first: colors, `files`, `likes`, `installs`, `liked` (with a session) |
| `GET /api/themes/:id/file` | anyone | its `.solanumtheme`; counts an install |
| `GET /api/themes/:id/preview` | anyone | its background picture |
| `POST`/`DELETE /api/themes/:id/like` | signed in | like it, or not |
| `POST /api/themes/:id/report` `{ reason }` | anyone | for review |
| `POST /api/themes` (body: the theme file) | signed in | sends it for review (202) |
| `GET /t#<payload>` | anyone | hands a theme link to Solanum |
| `/admin…` | Access | the review page and its API |

Sessions go in `Authorization: Bearer <token>`. Errors are `{ "error": "…" }`, in words the app shows as they are.
