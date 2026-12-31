# OpenAPI spec

`RouteSpecGenerator` turns the compiled route manifest into an OpenAPI 3.1
document: paths, typed parameters, route names as `operationId`,
`excludePrefixes`, a server URL. `hkm cli spec:generate` writes the same
document to a file.

**Why it matters:** no annotations and nothing executed — the manifest IS
what the router matches, so the spec cannot drift from the routes, and a
`{slug:slug}` is documented with the router's own regex.

## Files

| File | Role |
|---|---|
| `module.json` | The routes being documented, including `/internal/health` (left out) |
| `BookController.php` | A tiny books API |
| `SpecController.php` | `GET /openapi.json`, generated live from the manifest |
| `Tests/OpenApiSpecTest.php` | Paths, parameter schemas, exclusions, server URL, the HTTP route, the CLI command |

Bodies are not described: no `module.json` declaration carries them, and the
generator says so rather than invent shapes. `{id:num}` is emitted as
`type: integer` (no pattern), the other types as strings with the router's pattern.

## Run it

```sh
hkm run examples/OpenApiSpec
# or: php -S 127.0.0.1:8000 -t examples/OpenApiSpec/app/public examples/OpenApiSpec/app/public/index.php
```

```sh
curl http://127.0.0.1:8000/openapi.json
curl http://127.0.0.1:8000/books/1
curl -i http://127.0.0.1:8000/books/abc     # 404, as the spec says
```

## Test it

```sh
php vendor/bin/phpunit --testsuite Examples --filter OpenApiSpec
```
