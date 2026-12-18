using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Mvc.Testing;

namespace BlazorSample.Tests;

public sealed class RouteTests(WebApplicationFactory<Program> factory) : IClassFixture<WebApplicationFactory<Program>>
{
    private HttpClient CreateClient() =>
        factory.CreateClient(new WebApplicationFactoryClientOptions { AllowAutoRedirect = false });

    [Fact]
    public async Task HomePageRenders()
    {
        var response = await CreateClient().GetAsync("/");

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Contains("Blazor is running", await response.Content.ReadAsStringAsync());
        Assert.Equal("active", response.Headers.GetValues("x-builder-apps-proxy").Single());
    }

    [Fact]
    public async Task HealthReturnsOk()
    {
        var response = await CreateClient().GetAsync("/api/health");

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        Assert.Equal("ok", json.RootElement.GetProperty("status").GetString());
    }

    [Fact]
    public async Task VersionIdentifiesApp()
    {
        using var json = JsonDocument.Parse(await CreateClient().GetStringAsync("/api/version"));

        Assert.Equal("blazor", json.RootElement.GetProperty("app").GetString());
        Assert.StartsWith("10.", json.RootElement.GetProperty("frameworkVersion").GetString());
    }

    [Theory]
    [InlineData("/products/widget-1", HttpStatusCode.OK, "Widget 1")]
    [InlineData("/products/unknown", HttpStatusCode.NotFound, "Blazor page not found")]
    [InlineData("/missing-page", HttpStatusCode.NotFound, "Blazor page not found")]
    public async Task ProductRoutesReturnExpectedStatus(string path, HttpStatusCode status, string content)
    {
        var response = await CreateClient().GetAsync(path);

        Assert.Equal(status, response.StatusCode);
        Assert.Contains(content, await response.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task LegacyRedirectsHome()
    {
        var response = await CreateClient().GetAsync("/legacy");

        Assert.Equal(HttpStatusCode.Redirect, response.StatusCode);
        Assert.Equal("/", response.Headers.Location?.OriginalString);
    }

    [Fact]
    public async Task WhoamiAppliesForwardedHostAndProto()
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "/api/whoami");
        request.Headers.Add("X-Forwarded-Host", "public.example");
        request.Headers.Add("X-Forwarded-Proto", "https");
        request.Headers.Add("X-Forwarded-For", "203.0.113.10");

        var response = await CreateClient().SendAsync(request);

        using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        Assert.Equal("public.example", json.RootElement.GetProperty("host").GetString());
        Assert.Equal("https", json.RootElement.GetProperty("scheme").GetString());
        Assert.Equal("203.0.113.10", json.RootElement.GetProperty("remoteIp").GetString());
    }

    [Fact]
    public async Task FormPostRequiresAntiforgeryToken()
    {
        var client = factory.CreateClient();

        var forged = await client.PostAsync("/form", new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["_handler"] = "greeting",
            ["Model.Name"] = "forged",
        }));
        Assert.Equal(HttpStatusCode.BadRequest, forged.StatusCode);

        var page = await client.GetStringAsync("/form");
        var token = Regex.Match(page, "name=\"__RequestVerificationToken\" value=\"([^\"]+)\"").Groups[1].Value;
        Assert.NotEmpty(token);

        var accepted = await client.PostAsync("/form", new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["_handler"] = "greeting",
            ["__RequestVerificationToken"] = WebUtility.HtmlDecode(token),
            ["Model.Name"] = "Tester",
        }));
        Assert.Equal(HttpStatusCode.OK, accepted.StatusCode);
        Assert.Contains("Form received: Tester", await accepted.Content.ReadAsStringAsync());
    }
}
