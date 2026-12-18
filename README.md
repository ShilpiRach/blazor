# App Service Builder: Blazor sample

A .NET 10 Blazor Web App (Interactive Server) that serves as a compatibility
test fixture for hosting Blazor on App Service Builder. It exercises static
server rendering, streaming rendering, Interactive Server circuits over SignalR
WebSockets, enhanced forms with antiforgery, minimal APIs, and forwarded-header
handling behind the Builder proxy.

Every feature listed below is checked by [`scripts/verify.ps1`](scripts/verify.ps1).
The results so far come from local runs, both directly against the app and behind
a local simulator of the Builder proxy (Host rewrite, `X-Forwarded-Host`/`-Proto`,
stripping of client forwarding headers, unbuffered piping, 100 s idle timeout,
WebSocket tunneling). Nothing here has been verified on a live App Service
Builder deployment yet.

## Feature test matrix

| Feature | Route | How `verify.ps1` checks it | Builder expectation |
|---|---|---|---|
| Home page | `/` | 200, contains "Blazor is running" and the `blazor.web.js` script | Expected to work |
| Static SSR with request-time data | `/dynamic` | Two requests return different render IDs | Expected to work |
| Route parameter page | `/products/{slug}` | `widget-1` and `widget-2` return 200 with product content | Expected to work |
| Real 404 for unknown slug | `/products/unknown` | 404 status with the custom not-found page (`NavigationManager.NotFound()`) | Expected to work |
| Custom not-found page | `/missing-page` | 404 status with "Blazor page not found" (status code pages re-execute) | Expected to work |
| Middleware response header | `/middleware-check` | 200 and `x-builder-apps-proxy: active` | Expected to work |
| Redirect | `/legacy` | 302 with `Location: /` | Expected to work |
| Static asset from `wwwroot` | `/builder-check.txt` | 200 with expected text; `/_framework/blazor.web.js` also 200 | Expected to work |
| Health check | `/api/health` | 200 JSON `{"status":"ok"}` | Expected to work |
| Version | `/api/version` | 200 JSON with `"app":"blazor"`, ASP.NET Core and runtime versions | Expected to work |
| Forwarded host and scheme | `/api/whoami` | Reported host equals the `-BaseUrl` authority; with `-BehindProxy`, scheme is `https` | Untested on Builder |
| Streaming API | `/api/stream` | `ResponseHeadersRead` timing: first chunk ≥ 1 s before completion; 5 chunks | Untested on Builder |
| Streaming rendering | `/streaming` | `[StreamRendering]` shell ("Loading streamed data...") arrives ≥ 1 s before the streamed update | Untested on Builder |
| Enhanced form with antiforgery | `/form` | GET yields token and cookie; POST with token and `Origin: <BaseUrl origin>` returns 200 with the submitted value | Untested on Builder |
| Antiforgery rejection | `/form` | POST from `Origin: https://evil.example` without token returns 400; POST with cookie but no token returns 400 | Expected to work |
| Interactive Server counter | `/interactive` | Page renders; `/_blazor/negotiate` offers WebSockets; WebSocket upgrade returns 101; SignalR `blazorpack` handshake completes | Untested on Builder |

"Untested on Builder" rows depend on proxy behavior (forwarded headers,
unbuffered responses, WebSocket upgrades) that passed behind the local simulator
but still need a live deployment check.

## Deploy to App Service Builder

The repository root contains [`builder.yaml`](builder.yaml):

```yaml
components:
  - name: web
    role: web
    platform: dotnet
    platformVersion: "10"
    path: /
    build: dotnet publish src/BlazorSample/BlazorSample.csproj -c Release -o "$DESTINATION_DIR"
    run:
      port: 8080
      start: ASPNETCORE_URLS=http://0.0.0.0:8080 dotnet BlazorSample.dll
      healthCheckPath: /api/health
```

The custom `build` command publishes only the web project, because the root
also contains a solution and a test project. The app binds `0.0.0.0:8080`.

- **Portal:** create an app from this GitHub repository and keep the detected
  `builder.yaml` settings.
- **CLI:** follow the Builder CLI quickstart and run `builder app create` from a
  clone of this repository.

After deployment, run `verify.ps1` against the public URL with `-BehindProxy`.

### Required scale settings

- **Set Maximum replicas = 1.** Interactive Server circuits live in server memory
  and need every SignalR message from a browser to reach the same instance. With
  more than one replica and no sticky routing, circuits break and the antiforgery
  key ring is not shared.
- **Scale-to-zero drops circuits.** After about 5–6 minutes without new requests,
  the app can scale to zero. Open WebSockets do not keep it awake. Interactive
  pages then show the reconnect dialog and need a reload; in-memory counter state
  is lost.
- The proxy closes connections after 100 seconds without bytes. SignalR sends
  keep-alive pings every 15 seconds, so an idle circuit stays connected.

## Forwarded headers

App Service Builder terminates TLS and forwards requests with an internal `Host`.
The public host and scheme arrive only in `X-Forwarded-Host` and
`X-Forwarded-Proto: https`. [`Program.cs`](src/BlazorSample/Program.cs) runs
`UseForwardedHeaders()` first with:

- `ForwardedHeaders = XForwardedFor | XForwardedProto | XForwardedHost`
- `ForwardLimit = 1`, so only the right-most value (appended by the immediate proxy) is applied
- `KnownIPNetworks` and `KnownProxies` cleared

By default ASP.NET Core trusts forwarded headers only from loopback. The Builder
proxy reaches the app from an address that is not fixed or published, so the
default list would silently ignore the headers, and the app would generate
`http://` URLs and mark cookies non-`Secure`. Clearing the lists is acceptable
here because:

- The app is reachable only through the Builder proxy, which strips
  client-supplied forwarding headers and sets its own. A client cannot spoof
  `X-Forwarded-Host` or `X-Forwarded-Proto` end to end.
- `ForwardLimit = 1` ignores any additional values.

If you expose the app any other way, or know the proxy address range, restrict
trust with a comma-separated list of CIDRs:

```sh
ForwardedHeaders__KnownNetworks=10.0.0.0/8,172.16.0.0/12
```

`/api/whoami` reports `host`, `scheme`, `remoteIp`, and the original values
(`X-Original-Host`, `X-Original-Proto`) so you can confirm the configuration.
`UseHttpsRedirection` is intentionally not used because TLS ends at the proxy.

### Antiforgery and Origin

Blazor antiforgery is token-based: the form posts a `__RequestVerificationToken`
that must match the antiforgery cookie. It does not compare `Origin` with `Host`,
so the forwarded host does not affect form posts, unlike frameworks that check
Origin. A cross-origin POST without a valid token is rejected with 400. Behind
`X-Forwarded-Proto: https` the antiforgery cookie is `Secure`; browsers send it
over the public https URL as expected.

## Run locally

Requires the .NET 10 SDK.

```sh
dotnet test BlazorSample.slnx
dotnet publish src/BlazorSample/BlazorSample.csproj -c Release -o out/publish
cd out/publish
ASPNETCORE_URLS=http://0.0.0.0:8080 dotnet BlazorSample.dll
```

In PowerShell, set `$env:ASPNETCORE_URLS = 'http://0.0.0.0:8080'` before
`dotnet BlazorSample.dll`.

## Verify

`scripts/verify.ps1` requires PowerShell 7. It prints `PASS ...` lines and throws
on the first failure.

```powershell
# Directly against the app
pwsh -NoProfile -File .\scripts\verify.ps1 -BaseUrl http://localhost:8080

# Behind a proxy that sets X-Forwarded-Proto: https (Builder or a local simulator)
pwsh -NoProfile -File .\scripts\verify.ps1 -BaseUrl https://<app-host> -BehindProxy
```

Streaming checks use `HttpClient` with `HttpCompletionOption.ResponseHeadersRead`
and fail if the first meaningful bytes arrive less than 1 second before the
response completes (a buffered response).

## Proxy caveats found locally

- The antiforgery cookie is `Secure` behind `X-Forwarded-Proto: https`. When
  verifying through a plain-`http` local proxy, .NET `CookieContainer` will not
  send it, so `verify.ps1` disables automatic cookies and forwards the `Cookie`
  header itself. Browsers on the real https URL are unaffected.
- Right after startup the proxy may return 502 until Kestrel is listening; the
  health check covers this on Builder.

## License

[MIT](LICENSE.md)
