using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using BlazorSample.Components;
using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.HttpOverrides;

const string AppName = "blazor";

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddRazorComponents()
    .AddInteractiveServerComponents();

// App Service Builder terminates TLS at its edge and forwards requests to the app with an internal Host.
// The public host and scheme arrive only in X-Forwarded-Host / X-Forwarded-Proto. See README "Forwarded headers".
builder.Services.Configure<ForwardedHeadersOptions>(options =>
{
    options.ForwardedHeaders = ForwardedHeaders.XForwardedFor
        | ForwardedHeaders.XForwardedProto
        | ForwardedHeaders.XForwardedHost;

    // Only the right-most value of each header (the one appended by the immediate proxy) is applied.
    options.ForwardLimit = 1;

    // The Builder proxy address is not fixed, so the default loopback-only trust list would ignore
    // its headers. Clear it unless explicit networks are configured (ForwardedHeaders__KnownNetworks).
    options.KnownIPNetworks.Clear();
    options.KnownProxies.Clear();
    var networks = builder.Configuration["ForwardedHeaders:KnownNetworks"];
    if (!string.IsNullOrWhiteSpace(networks))
    {
        foreach (var network in networks.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            options.KnownIPNetworks.Add(System.Net.IPNetwork.Parse(network));
        }
    }
});

var app = builder.Build();

app.UseForwardedHeaders();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Error", createScopeForErrors: true);
    app.UseHsts();
}

app.Use(async (context, next) =>
{
    context.Response.Headers["x-builder-apps-proxy"] = "active";
    await next(context);
});

app.UseStatusCodePagesWithReExecute("/not-found", createScopeForStatusCodePages: true);

app.UseAntiforgery();

app.MapStaticAssets();

var frameworkVersion = GetInformationalVersion(typeof(ComponentBase).Assembly);

app.MapGet("/api/health", () => Results.Json(new { status = "ok", app = AppName }));

app.MapGet("/api/version", () => Results.Json(new
{
    app = AppName,
    framework = "ASP.NET Core Blazor",
    frameworkVersion,
    runtime = RuntimeInformation.FrameworkDescription,
    runtimeVersion = Environment.Version.ToString(),
    os = RuntimeInformation.OSDescription,
}));

app.MapGet("/api/whoami", (HttpContext context) => Results.Json(new
{
    host = context.Request.Host.Value,
    scheme = context.Request.Scheme,
    isHttps = context.Request.IsHttps,
    remoteIp = context.Connection.RemoteIpAddress?.ToString(),
    originalHost = context.Request.Headers["X-Original-Host"].ToString(),
    originalProto = context.Request.Headers["X-Original-Proto"].ToString(),
}));

app.MapGet("/api/stream", async (HttpContext context) =>
{
    context.Response.ContentType = "text/event-stream";
    context.Response.Headers.CacheControl = "no-cache, no-transform";
    context.Features.Get<IHttpResponseBodyFeature>()?.DisableBuffering();

    for (var i = 1; i <= 5; i++)
    {
        var payload = Encoding.UTF8.GetBytes($"data: chunk {i} at {DateTimeOffset.UtcNow:O}\n\n");
        await context.Response.Body.WriteAsync(payload, context.RequestAborted);
        await context.Response.Body.FlushAsync(context.RequestAborted);
        if (i < 5)
        {
            await Task.Delay(TimeSpan.FromMilliseconds(500), context.RequestAborted);
        }
    }
});

app.MapGet("/legacy", () => Results.Redirect("/", permanent: false));

app.MapRazorComponents<App>()
    .AddInteractiveServerRenderMode();

app.Run();

static string GetInformationalVersion(Assembly assembly)
{
    var version = assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion
        ?? assembly.GetName().Version?.ToString()
        ?? "unknown";
    var metadata = version.IndexOf('+');
    return metadata >= 0 ? version[..metadata] : version;
}

public partial class Program;
