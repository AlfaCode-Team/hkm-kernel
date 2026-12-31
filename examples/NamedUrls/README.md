# Named and signed URLs

Build links from route names, and sign links so they cannot be tampered with.

**What it shows**

- `UrlGenerator` is injected into a controller. `route('members.show', ['id' => 7])`
  gives `/members/7`; `absolute: true` prefixes `APP_URL`. Extra parameters
  become the query string; a value of the wrong type (`{id:num}` given `abc`)
  or an unknown name throws instead of producing a dead link.
- `/invites/{id}/link` mints a signed link with `signedRoute(..., expiresIn: 3600)`;
  `/invites/{id}/accept` checks it with `hasValidSignature()`. A changed id,
  an extended `expires`, a missing or foreign signature, or an expired link
  is refused (403).

**Why it matters:** a project can move or override a route and every link
built by name follows it. Signed links (email verification, invitations) need
no database lookup: the HMAC (keyed by `APP_KEY`) proves the URL is the one
the app issued.

`UrlGenerator` reads the system clock (`time()`) and takes no clock, so the
test checks expiry with a negative lifetime rather than by waiting.

## Files

| File | Role |
|---|---|
| `module.json` | Three named routes |
| `Provider.php` | The module; `UrlGenerator` comes from the kernel |
| `InviteController.php` | Builds, signs and verifies links |
| `proj.json`, `app/` | The runnable project (`APP_URL` defaults to `http://127.0.0.1:8000`) |
| `Tests/NamedUrlsTest.php` | Names, types, and the signed-link round trip over HTTP |

## Run it

```sh
hkm run examples/NamedUrls
# or, with PHP alone, from the kernel's root folder:
php -S 127.0.0.1:8000 -t examples/NamedUrls/app/public examples/NamedUrls/app/public/index.php
```

Then:

```sh
curl http://127.0.0.1:8000/members/7          # relative and absolute links by name
curl http://127.0.0.1:8000/invites/7/link     # {"url":"/invites/7/accept?expires=…&signature=…"}
curl "http://127.0.0.1:8000<url from above>"  # {"accepted":7}
curl -i http://127.0.0.1:8000/invites/7/accept # 403: no signature
# change the 7 in the signed url to 8, or edit expires: 403
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter NamedUrls
```
