using System.Collections.Concurrent;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace OmniRCM.Rcm;

public enum ForgeKind { GitHub, GitLab, Gitea }

public sealed record ForgeAsset(string Name, string FileName, string Url);

public sealed record ForgeRelease(string Tag, IReadOnlyList<ForgeAsset> Assets);

public sealed record ProbeResult(HttpStatusCode Status, JsonObject? Body);

public sealed record ForgeTarget(string Scheme, string Host, IReadOnlyList<string> Segments, ForgeKind? Kind)
{
    public string BaseUrl => $"{Scheme}://{Host}";

    public string ProjectPath(ForgeKind kind) =>
        string.Join('/', kind == ForgeKind.GitLab ? Segments : Segments.Take(2));
}

public static class GitForge
{
    public const string Auto = "auto";

    private static readonly ConcurrentDictionary<string, ForgeKind> Detected = new(StringComparer.OrdinalIgnoreCase);

    public static ForgeKind? ParseKind(string? forge) => forge?.Trim().ToLowerInvariant() switch
    {
        "github"                           => ForgeKind.GitHub,
        "gitlab"                           => ForgeKind.GitLab,
        "gitea" or "forgejo" or "codeberg" => ForgeKind.Gitea,
        _                                  => null,
    };

    public static bool TryParse(string? input, string? forge, out ForgeTarget target, out string error)
    {
        target = null!;
        error  = "";

        string text = (input ?? "").Trim();
        if (text.Length == 0)
        {
            error = "Repository is required.";
            return false;
        }

        ForgeKind? explicitKind = ParseKind(forge);
        string  scheme = Uri.UriSchemeHttps;
        string? host   = null;
        string  path   = text;

        if (text.Contains("://"))
        {
            if (!Uri.TryCreate(text, UriKind.Absolute, out var uri) ||
                (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp))
            {
                error = "That is not a valid repository URL.";
                return false;
            }
            scheme = uri.Scheme;
            host   = uri.Authority;
            path   = uri.AbsolutePath;
        }

        var segments = path.Split('/', StringSplitOptions.RemoveEmptyEntries)
            .Select(s => Uri.UnescapeDataString(s))
            .Select(s => s.Length > 4 && s.EndsWith(".git", StringComparison.OrdinalIgnoreCase) ? s[..^4] : s)
            .ToList();

        if (host is null && segments.Count >= 3 && segments[0].Contains('.'))
        {
            host = segments[0];
            segments.RemoveAt(0);
        }

        int dash = segments.IndexOf("-");
        if (dash >= 0) segments = segments.Take(dash).ToList();

        if (segments.Count < 2)
        {
            error = "Repository must be in the form owner/repo, or a full repository URL.";
            return false;
        }

        ForgeKind? kind = explicitKind;
        if (host is null)
        {
            if (explicitKind is null && segments.Count != 2)
            {
                error = "Use owner/repo for GitHub, or paste the full repository URL.";
                return false;
            }

            host = explicitKind switch
            {
                ForgeKind.GitLab => "gitlab.com",
                ForgeKind.Gitea  => "codeberg.org",
                _                => "github.com",
            };
            kind ??= ForgeKind.GitHub;
        }
        else
        {
            kind ??= KindFromHost(host);
        }

        target = new ForgeTarget(scheme, host, segments, kind);
        return true;
    }

    public static async Task<ForgeRelease> GetLatestReleaseAsync(
        HttpClient http, string repo, string? forge, CancellationToken ct)
    {
        if (!TryParse(repo, forge, out var target, out string error))
            throw new FormatException(error);

        var kind = target.Kind ?? await DetectAsync(http, target, ct);

        return kind switch
        {
            ForgeKind.GitLab => await FetchGitLabAsync(http, target, ct),
            ForgeKind.Gitea  => await FetchGitHubStyleAsync(http, $"{target.BaseUrl}/api/v1/repos/{EscapedPath(target, kind)}/releases/latest", ct),
            _                => await FetchGitHubStyleAsync(http, $"{GitHubApiBase(target)}/repos/{EscapedPath(target, kind)}/releases/latest", ct),
        };
    }

    private static ForgeKind? KindFromHost(string host)
    {
        string h = host.Split(':')[0].ToLowerInvariant();

        if (h is "github.com" or "www.github.com") return ForgeKind.GitHub;
        if (h == "gitlab.com" || h.StartsWith("gitlab.")) return ForgeKind.GitLab;
        if (h == "codeberg.org" || h.StartsWith("gitea.") || h.StartsWith("forgejo.") || h.StartsWith("codeberg."))
            return ForgeKind.Gitea;

        return null;
    }

    private static string GitHubApiBase(ForgeTarget target) =>
        KindFromHost(target.Host) == ForgeKind.GitHub ? "https://api.github.com" : $"{target.BaseUrl}/api/v3";

    private static string EscapedPath(ForgeTarget target, ForgeKind kind) =>
        string.Join('/', target.ProjectPath(kind).Split('/').Select(s => Uri.EscapeDataString(s)));

    private static async Task<ForgeRelease> FetchGitHubStyleAsync(HttpClient http, string url, CancellationToken ct)
    {
        var root = JsonNode.Parse(await http.GetStringAsync(url, ct));
        string tag = root?["tag_name"]?.GetValue<string>() ?? "";

        var assets = new List<ForgeAsset>();
        foreach (var asset in root?["assets"]?.AsArray() ?? [])
        {
            string? name = asset?["name"]?.GetValue<string>();
            string? link = asset?["browser_download_url"]?.GetValue<string>();
            if (name is null || link is null) continue;
            assets.Add(new ForgeAsset(name, name, link));
        }

        return new ForgeRelease(tag, assets);
    }

    private static async Task<ForgeRelease> FetchGitLabAsync(HttpClient http, ForgeTarget target, CancellationToken ct)
    {
        string project = Uri.EscapeDataString(target.ProjectPath(ForgeKind.GitLab));
        string url     = $"{target.BaseUrl}/api/v4/projects/{project}/releases?per_page=1";

        var releases = JsonNode.Parse(await http.GetStringAsync(url, ct))?.AsArray();
        if (releases is not { Count: > 0 })
            throw new InvalidOperationException("No releases found for this project.");

        var release = releases[0];
        string tag  = release?["tag_name"]?.GetValue<string>() ?? "";

        var assets = new List<ForgeAsset>();
        foreach (var link in release?["assets"]?["links"]?.AsArray() ?? [])
        {
            string? label = link?["name"]?.GetValue<string>();
            string? href  = link?["direct_asset_url"]?.GetValue<string>() ?? link?["url"]?.GetValue<string>();
            if (href is null) continue;

            string? file = FileNameFromUrl(href) ?? SafeFileName(label ?? "");
            if (file is null) continue;

            assets.Add(new ForgeAsset(label ?? file, file, href));
        }

        return new ForgeRelease(tag, assets);
    }

    private static async Task<ForgeKind> DetectAsync(HttpClient http, ForgeTarget target, CancellationToken ct)
    {
        if (Detected.TryGetValue(target.Host, out var known)) return known;

        ForgeKind? found = null;

        var gitea = await ProbeAsync(http, $"{target.BaseUrl}/api/v1/version", ct);
        if (gitea is { Status: HttpStatusCode.OK, Body: { } giteaBody } && giteaBody.ContainsKey("version"))
        {
            found = ForgeKind.Gitea;
        }
        else
        {
            var gitlab = await ProbeAsync(http, $"{target.BaseUrl}/api/v4/version", ct);
            if (gitlab is { Status: HttpStatusCode.OK or HttpStatusCode.Unauthorized, Body: { } gitlabBody } &&
                (gitlabBody.ContainsKey("version") || gitlabBody.ContainsKey("message")))
                found = ForgeKind.GitLab;
        }

        if (found is null)
            throw new InvalidOperationException(
                $"Could not detect which git forge runs at {target.Host}. Remove this source and add it again with the forge type selected.");

        Detected[target.Host] = found.Value;
        return found.Value;
    }

    private static async Task<ProbeResult?> ProbeAsync(
        HttpClient http, string url, CancellationToken ct)
    {
        try
        {
            using var resp = await http.GetAsync(url, ct);

            JsonObject? body = null;
            try { body = JsonNode.Parse(await resp.Content.ReadAsStringAsync(ct)) as JsonObject; }
            catch (JsonException) { }

            return new ProbeResult(resp.StatusCode, body);
        }
        catch (HttpRequestException) { return null; }
        catch (TaskCanceledException) when (!ct.IsCancellationRequested) { return null; }
    }

    private static string? FileNameFromUrl(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return null;
        string name = Uri.UnescapeDataString(Path.GetFileName(uri.AbsolutePath.TrimEnd('/')));
        return SafeFileName(name);
    }

    private static string? SafeFileName(string name)
    {
        foreach (char c in Path.GetInvalidFileNameChars()) name = name.Replace(c, '_');
        name = name.Trim();
        return name.Length == 0 ? null : name;
    }
}
