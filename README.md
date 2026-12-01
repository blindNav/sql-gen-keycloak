# sql-gen-keycloak

The Keycloak identity provider of the sql-gen Text-to-SQL chatbot: realm `sqlgen` in **development mode** (HTTP on
127.0.0.1, dev-file database). Keycloak authenticates; the API (`../sql-gen`) keeps authorizing from its `meta`
schema.

## Start

```bash
./kc.sh up          # env file, download (SHA-256 pinned), start on http://localhost:8180, passwords, check
```

Or with Docker: `./kc.sh env`, `docker compose up -d`, then `./kc.sh wait && ./kc.sh passwords && ./kc.sh check`.
`./kc.sh --help` lists every command.

## What the realm holds

| Item | Value |
|---|---|
| Issuer | `http://localhost:8180/realms/sqlgen` = `OIDC_ISSUER_URI` of the API (compared byte for byte) |
| Client `sql-gen-api` | the API: audience only, every flow off |
| Client `sql-gen-ui` | the chat UI `../sql-gen-ui`: public, authorization code + PKCE S256, redirect URI and post-logout URI `http://localhost:5173/`, web origin `http://localhost:5173`; an audience mapper puts `sql-gen-api` into `aud`. Direct access grants (password grant) are on in this dev realm only, for curl and `run.sh ask` / `embed` |
| Users | the twelve seeded users of `meta.app_user` (`an.nguyen` … `quyen.mai`) with fixed ids `00000000-0000-4000-8000-<n in 12 hex digits>` (U001 → `…000000000001`); the API maps the token's `sub` to `meta.app_user.idp_subject`. `quyen.mai` is disabled (INACTIVE in `meta`) |
| Passwords | none in the realm file; `./kc.sh passwords` sets `SQLGEN_TEST_PASSWORD` of `.env` for every user |
| Tokens | RS256, access token lifespan 5 min, no roles used by the API |
| Login protection | brute-force detection on, password policy `length(12)` |

## Changing the realm

The realm file is imported only into an empty server. After editing `realm/sqlgen-realm.json` (clients, redirect
URIs, users):

```bash
./kc.sh reset --yes && ./kc.sh up
```

This deletes the dev data (sessions, signing keys); the passwords are set again from `.env`. Keep these in step:

- a new redirect URI or port of the UI: `redirectUris`, `webOrigins` and `post.logout.redirect.uris` of
  `sql-gen-ui`, and `VITE_OIDC_REDIRECT_URI` of `../sql-gen-ui`;
- a new user: an entry with a fixed id here and a `meta.app_user` row with that `idp_subject` in `../sql-gen`.

## Not for production

`start-dev` serves plain HTTP and keeps its data in a file. A shared deployment needs `start` with TLS, its own
database (never `data_hub`), direct access grants off, and an issuer URL that the API is configured with.

## Upgrading Keycloak

Change `KC_VERSION` and `KC_SHA256` in `kc.sh` (the SHA-256 that Maven Central publishes for
`org.keycloak:keycloak-quarkus-dist:<version>` tar.gz) and the image tag in `compose.yaml` together.
