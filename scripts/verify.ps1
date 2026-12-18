param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern("^https?://")]
    [string]$BaseUrl,

    # Set when BaseUrl is App Service Builder or the local proxy simulator: /api/whoami must then report https.
    [switch]$BehindProxy
)

$ErrorActionPreference = "Stop"
$base = $BaseUrl.TrimEnd("/")
$baseUri = [Uri]$base
$baseOrigin = $baseUri.GetLeftPart([UriPartial]::Authority)
$publicAuthority = if ($baseUri.IsDefaultPort) { $baseUri.Host } else { "$($baseUri.Host):$($baseUri.Port)" }

function New-Client {
    param([bool]$AllowRedirect = $true)
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $AllowRedirect
    # Cookies are handled explicitly: behind HTTPS forwarding the antiforgery cookie is Secure, which
    # CookieContainer would refuse to send to an http:// simulator URL.
    $handler.UseCookies = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    return $client
}

function Assert-Response {
    param(
        [string]$Path,
        [int]$ExpectedStatus,
        [string]$ExpectedContent,
        [hashtable]$ExpectedHeaders = @{}
    )

    try {
        $response = Invoke-WebRequest -Uri "$base$Path" -SkipHttpErrorCheck -MaximumRedirection 0
    }
    catch {
        throw "Request to $Path failed: $($_.Exception.Message)"
    }

    if ($response.StatusCode -ne $ExpectedStatus) {
        throw "$Path returned $($response.StatusCode); expected $ExpectedStatus."
    }

    $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
    if ($ExpectedContent -and $content -notmatch [regex]::Escape($ExpectedContent)) {
        throw "$Path did not contain expected content: $ExpectedContent"
    }

    foreach ($header in $ExpectedHeaders.GetEnumerator()) {
        $actual = $response.Headers[$header.Key] -join ","
        if ($actual -ne $header.Value) {
            throw "$Path header $($header.Key) was '$actual'; expected '$($header.Value)'."
        }
    }

    Write-Host "PASS $Path ($ExpectedStatus)"
    return $content
}

function Assert-Redirect {
    param(
        [string]$Path,
        [int]$ExpectedStatus,
        [string]$ExpectedLocation
    )

    $client = New-Client -AllowRedirect $false
    try {
        $response = $client.GetAsync("$base$Path").GetAwaiter().GetResult()
        $statusCode = [int]$response.StatusCode
        $location = $response.Headers.Location.OriginalString

        if ($statusCode -ne $ExpectedStatus) {
            throw "$Path returned $statusCode; expected $ExpectedStatus."
        }
        if ($location -ne $ExpectedLocation) {
            throw "$Path redirected to '$location'; expected '$ExpectedLocation'."
        }

        Write-Host "PASS $Path ($ExpectedStatus -> $ExpectedLocation)"
    }
    finally {
        $client.Dispose()
    }
}

# Reads a response incrementally and records when each marker first appears.
# Fails when the first marker does not arrive at least MinimumGapSeconds before the final marker
# and before the response completes, which is what a buffering proxy would cause.
function Assert-Streaming {
    param(
        [string]$Path,
        [string]$FirstMarker,
        [string]$FinalMarker,
        [double]$MinimumGapSeconds = 1.0
    )

    $client = New-Client
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, "$base$Path")
        $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ([int]$response.StatusCode -ne 200) {
            throw "$Path returned $([int]$response.StatusCode); expected 200."
        }

        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $buffer = [byte[]]::new(8192)
        $text = [Text.StringBuilder]::new()
        $firstAt = $null
        $finalAt = $null
        while (($read = $stream.ReadAsync($buffer, 0, $buffer.Length).GetAwaiter().GetResult()) -gt 0) {
            [void]$text.Append([Text.Encoding]::UTF8.GetString($buffer, 0, $read))
            $current = $text.ToString()
            if ($null -eq $firstAt -and $current.Contains($FirstMarker)) { $firstAt = $stopwatch.Elapsed.TotalSeconds }
            if ($null -eq $finalAt -and $current.Contains($FinalMarker)) { $finalAt = $stopwatch.Elapsed.TotalSeconds }
        }
        $completedAt = $stopwatch.Elapsed.TotalSeconds

        if ($null -eq $firstAt) { throw "$Path never returned '$FirstMarker'." }
        if ($null -eq $finalAt) { throw "$Path never returned '$FinalMarker'." }

        $gap = $finalAt - $firstAt
        $toCompletion = $completedAt - $firstAt
        $summary = "first {0:N2}s, final {1:N2}s, complete {2:N2}s" -f $firstAt, $finalAt, $completedAt
        if ($gap -lt $MinimumGapSeconds -or $toCompletion -lt $MinimumGapSeconds) {
            throw "$Path appears buffered: $summary (needed >= $MinimumGapSeconds s between first and final bytes)."
        }

        Write-Host "PASS $Path streamed ($summary)"
        return $text.ToString()
    }
    finally {
        $client.Dispose()
    }
}

function Get-SetCookieHeader {
    param([System.Net.Http.HttpResponseMessage]$Response)
    $values = $null
    if (-not $Response.Headers.TryGetValues("Set-Cookie", [ref]$values)) { return "" }
    return ($values | ForEach-Object { ($_ -split ";")[0] }) -join "; "
}

function Get-HiddenInputs {
    param([string]$Html)
    $fields = [ordered]@{}
    foreach ($match in [regex]::Matches($Html, '<input[^>]*type="hidden"[^>]*>')) {
        $name = [regex]::Match($match.Value, 'name="([^"]+)"').Groups[1].Value
        $value = [regex]::Match($match.Value, 'value="([^"]*)"').Groups[1].Value
        if ($name) { $fields[$name] = [Net.WebUtility]::HtmlDecode($value) }
    }
    return $fields
}

function Send-Form {
    param(
        [hashtable]$Fields,
        [string]$Origin,
        [string]$Cookie
    )

    $client = New-Client
    try {
        $pairs = [System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string, string]]]::new()
        foreach ($field in $Fields.GetEnumerator()) {
            $pairs.Add([System.Collections.Generic.KeyValuePair[string, string]]::new($field.Key, $field.Value))
        }
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$base/form")
        $request.Content = [System.Net.Http.FormUrlEncodedContent]::new($pairs)
        [void]$request.Headers.TryAddWithoutValidation("Origin", $Origin)
        [void]$request.Headers.TryAddWithoutValidation("Referer", "$Origin/form")
        # Accept header sent by blazor.web.js for an enhanced form submission.
        [void]$request.Headers.TryAddWithoutValidation("Accept", "text/html; blazor-enhanced-nav=on")
        if ($Cookie) { [void]$request.Headers.TryAddWithoutValidation("Cookie", $Cookie) }
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        return [pscustomobject]@{
            Status  = [int]$response.StatusCode
            Content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
    }
    finally {
        $client.Dispose()
    }
}

# --- Pages, routing, middleware, static assets ---------------------------------------------------

[void](Assert-Response -Path "/" -ExpectedStatus 200 -ExpectedContent "Blazor is running")
[void](Assert-Response -Path "/" -ExpectedStatus 200 -ExpectedContent "_framework/blazor.web")

$first = Assert-Response -Path "/dynamic" -ExpectedStatus 200 -ExpectedContent "Dynamic server-rendered page"
$second = Invoke-WebRequest -Uri "$base/dynamic"
$firstId = [regex]::Match($first, 'id="render-id">([0-9a-f]+)<').Groups[1].Value
$secondId = [regex]::Match($second.Content, 'id="render-id">([0-9a-f]+)<').Groups[1].Value
if (-not $firstId -or $firstId -eq $secondId) {
    throw "/dynamic did not render request-time data (render IDs '$firstId' and '$secondId')."
}
Write-Host "PASS /dynamic renders per request"

[void](Assert-Response -Path "/products/widget-1" -ExpectedStatus 200 -ExpectedContent "Widget 1")
[void](Assert-Response -Path "/products/widget-2" -ExpectedStatus 200 -ExpectedContent "Widget 2")
[void](Assert-Response -Path "/products/unknown" -ExpectedStatus 404 -ExpectedContent "Blazor page not found")
[void](Assert-Response -Path "/missing-page" -ExpectedStatus 404 -ExpectedContent "Blazor page not found")
[void](Assert-Response -Path "/middleware-check" -ExpectedStatus 200 -ExpectedContent "Middleware check reached Blazor" -ExpectedHeaders @{
    "x-builder-apps-proxy" = "active"
})
Assert-Redirect -Path "/legacy" -ExpectedStatus 302 -ExpectedLocation "/"
[void](Assert-Response -Path "/builder-check.txt" -ExpectedStatus 200 -ExpectedContent "Blazor static asset served from wwwroot")
[void](Assert-Response -Path "/_framework/blazor.web.js" -ExpectedStatus 200)

# --- Minimal APIs and forwarded headers ----------------------------------------------------------

[void](Assert-Response -Path "/api/health" -ExpectedStatus 200 -ExpectedContent '"status":"ok"')
[void](Assert-Response -Path "/api/version" -ExpectedStatus 200 -ExpectedContent '"app":"blazor"')

$whoami = Invoke-RestMethod -Uri "$base/api/whoami"
if ($whoami.host -ne $publicAuthority) {
    throw "/api/whoami reported host '$($whoami.host)'; expected the public host '$publicAuthority'. Forwarded headers are not applied."
}
$expectedScheme = if ($BehindProxy) { "https" } else { $baseUri.Scheme }
if ($whoami.scheme -ne $expectedScheme) {
    throw "/api/whoami reported scheme '$($whoami.scheme)'; expected '$expectedScheme'."
}
Write-Host "PASS /api/whoami (host $($whoami.host), scheme $($whoami.scheme))"

# --- Streaming -------------------------------------------------------------------------------------

$streamText = Assert-Streaming -Path "/api/stream" -FirstMarker "data: chunk 1 " -FinalMarker "data: chunk 5 "
$chunkCount = ([regex]::Matches($streamText, "data: chunk \d")).Count
if ($chunkCount -ne 5) { throw "/api/stream returned $chunkCount chunks; expected 5." }
Write-Host "PASS /api/stream returned 5 chunks"

[void](Assert-Streaming -Path "/streaming" -FirstMarker "Loading streamed data..." -FinalMarker "Streamed data loaded at")

# --- Enhanced form with antiforgery ----------------------------------------------------------------

$client = New-Client
try {
    $formResponse = $client.GetAsync("$base/form").GetAwaiter().GetResult()
    $formHtml = $formResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $cookie = Get-SetCookieHeader -Response $formResponse
}
finally {
    $client.Dispose()
}
$hidden = Get-HiddenInputs -Html $formHtml
if (-not $hidden.Contains("__RequestVerificationToken")) { throw "/form did not render an antiforgery token." }
if ($cookie -notmatch "\.AspNetCore\.Antiforgery\.") { throw "/form did not set an antiforgery cookie." }
Write-Host "PASS /form GET rendered antiforgery token and cookie"

$fields = @{}
foreach ($entry in $hidden.GetEnumerator()) { $fields[$entry.Key] = $entry.Value }
$fields["Model.Name"] = "Builder test"
$result = Send-Form -Fields $fields -Origin $baseOrigin -Cookie $cookie
if ($result.Status -ne 200 -or $result.Content -notmatch "Form received: Builder test") {
    throw "/form same-origin POST with antiforgery token returned $($result.Status) without the expected result."
}
Write-Host "PASS /form POST with token and Origin $baseOrigin (200)"

$forged = Send-Form -Fields @{ "_handler" = "greeting"; "Model.Name" = "forged" } -Origin "https://evil.example" -Cookie ""
if ($forged.Status -ne 400) {
    throw "/form cross-origin POST without antiforgery token returned $($forged.Status); expected 400."
}
Write-Host "PASS /form cross-origin POST without token rejected (400)"

$missingToken = Send-Form -Fields @{ "_handler" = "greeting"; "Model.Name" = "no token" } -Origin $baseOrigin -Cookie $cookie
if ($missingToken.Status -ne 400) {
    throw "/form POST with cookie but no token returned $($missingToken.Status); expected 400."
}
Write-Host "PASS /form POST without request token rejected (400)"

# --- Interactive Server: SignalR negotiate + WebSocket handshake ---------------------------------

[void](Assert-Response -Path "/interactive" -ExpectedStatus 200 -ExpectedContent "Interactive Server counter")

$negotiate = Invoke-WebRequest -Uri "$base/_blazor/negotiate?negotiateVersion=1" -Method Post -SkipHttpErrorCheck
if ($negotiate.StatusCode -ne 200) { throw "/_blazor/negotiate returned $($negotiate.StatusCode); expected 200." }
$negotiateBody = $negotiate.Content | ConvertFrom-Json
$transports = @($negotiateBody.availableTransports | ForEach-Object { $_.transport })
if ($transports -notcontains "WebSockets") {
    throw "/_blazor/negotiate did not offer WebSockets (offered: $($transports -join ', '))."
}
Write-Host "PASS /_blazor/negotiate offers WebSockets ($($transports -join ', '))"

$wsScheme = if ($baseUri.Scheme -eq "https") { "wss" } else { "ws" }
$wsUri = [Uri]("{0}://{1}/_blazor?id={2}" -f $wsScheme, $publicAuthority, [Uri]::EscapeDataString($negotiateBody.connectionToken))
$socket = [System.Net.WebSockets.ClientWebSocket]::new()
$socket.Options.CollectHttpResponseDetails = $true
$socket.Options.SetRequestHeader("Origin", $baseOrigin)
$cts = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(15))
try {
    try {
        [void]$socket.ConnectAsync($wsUri, $cts.Token).GetAwaiter().GetResult()
    }
    catch {
        throw "WebSocket upgrade to /_blazor failed (HTTP $([int]$socket.HttpStatusCode)): $($_.Exception.Message)"
    }
    if ([int]$socket.HttpStatusCode -ne 101) {
        throw "WebSocket upgrade returned HTTP $([int]$socket.HttpStatusCode); expected 101."
    }
    Write-Host "PASS /_blazor WebSocket upgrade (101)"

    $handshake = [Text.Encoding]::UTF8.GetBytes('{"protocol":"blazorpack","version":1}' + [char]0x1e)
    [void]$socket.SendAsync([ArraySegment[byte]]::new($handshake), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).GetAwaiter().GetResult()
    $buffer = [byte[]]::new(4096)
    $received = $socket.ReceiveAsync([ArraySegment[byte]]::new($buffer), $cts.Token).GetAwaiter().GetResult()
    $reply = [Text.Encoding]::UTF8.GetString($buffer, 0, $received.Count).TrimEnd([char]0x1e)
    if ($reply -ne "{}") {
        throw "SignalR handshake over WebSocket returned '$reply'; expected '{}'."
    }
    Write-Host "PASS /_blazor SignalR handshake (blazorpack) completed"

    [void]$socket.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "verify complete", $cts.Token).GetAwaiter().GetResult()
}
finally {
    $socket.Dispose()
    $cts.Dispose()
}

Write-Host "All Blazor endpoint checks passed."
