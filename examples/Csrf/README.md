# Csrf — stateless CSRF protection with `CsrfTokenLayer`

`CsrfTokenLayer` is a kernel security layer: every unsafe request (POST, PUT,
DELETE, …) must carry an HMAC-signed token, checked before any module loads.

**Benefit:** cross-site form posts are refused with 403 at the gateway, with no
server-side token table and no cookie to trust — a token cannot be made without
`APP_KEY`, and it expires on its own.

## What it shows

- GET/HEAD/OPTIONS pass without a token.
- POST without a token → 403 `CSRF token missing.` (`security.denied` envelope).
- A token minted with `CsrfTokenLayer::make(APP_KEY)` (the page's job, see
  `FormController::token`) passes in the `X-CSRF-Token` header **or** the
  `_csrf_token` form field.
- A forged token → 403 `CSRF token invalid or expired.`
- Expiry, tested with an injected `ClockPort` (`AlfacodeTeam\Ground\Fakes\FrozenClock`)
  instead of sleeping: valid inside `lifetime`, refused after.
- `exemptPaths` — webhooks that carry their own signature skip the check.
- `bindCookie` — `issue($request)` pins a token to one session cookie; it is
  refused for any other session.

## Files

| File | Role |
|---|---|
| `Provider.php`, `module.json` | the `forms` module: `GET /forms/token`, `POST /forms/comments`, `POST /forms/webhooks/stripe` |
| `FormController.php` | hands out a token; the POST actions contain no CSRF code at all |
| `Tests/CsrfTest.php` | boots a real kernel with the layer and posts real requests |

Wiring:

```php
->withSecurity([
    new CsrfTokenLayer(exemptPaths: ['/forms/webhooks']),   // secret defaults to APP_KEY
])
```

An empty `APP_KEY` makes the layer deny every unsafe request (fails closed).

## Run

```sh
php vendor/bin/phpunit --testsuite Examples --filter Csrf
```

## Run it

```sh
hkm run examples/Csrf
# or
php -S 127.0.0.1:8000 -t examples/Csrf/app/public examples/Csrf/app/public/index.php
```

```sh
curl -i http://127.0.0.1:8000/forms/token                                   # 200 {"token": "..."}
curl -i -X POST -d "body=hi" http://127.0.0.1:8000/forms/comments           # 403 CSRF token missing.

TOKEN=$(curl -s http://127.0.0.1:8000/forms/token | php -r 'echo json_decode(stream_get_contents(STDIN))->token;')
curl -i -X POST -H "X-CSRF-Token: $TOKEN" -d "body=hi" http://127.0.0.1:8000/forms/comments   # 201, header
curl -i -X POST -d "body=hi&_csrf_token=$TOKEN" http://127.0.0.1:8000/forms/comments          # 201, form field
curl -i -X POST -H "X-CSRF-Token: ${TOKEN}0" -d "body=hi" http://127.0.0.1:8000/forms/comments # 403 invalid
curl -i -X POST -d "id=evt_1" http://127.0.0.1:8000/forms/webhooks/stripe   # 200, exempt path
```

The dev `APP_KEY` comes from `ExampleApp`; set your own in the environment for anything real.
