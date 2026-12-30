package io.github.omnircm.rcm

import android.net.Uri
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.io.IOException
import java.net.URI
import java.util.concurrent.ConcurrentHashMap

enum class ForgeKind { GITHUB, GITLAB, GITEA }

data class ForgeAsset(val name: String, val fileName: String, val url: String)

data class ForgeRelease(val tag: String, val assets: List<ForgeAsset>)

data class ForgeTarget(
    val scheme: String,
    val host: String,
    val segments: List<String>,
    val kind: ForgeKind?,
) {
    val baseUrl: String get() = "$scheme://$host"

    fun projectPath(kind: ForgeKind): String =
        (if (kind == ForgeKind.GITLAB) segments else segments.take(2)).joinToString("/")
}

object GitForge {

    const val AUTO = "auto"

    val forgeKeys = listOf(AUTO, "github", "gitlab", "gitea")

    private val detected = ConcurrentHashMap<String, ForgeKind>()

    fun parseKind(forge: String?): ForgeKind? = when (forge?.trim()?.lowercase()) {
        "github" -> ForgeKind.GITHUB
        "gitlab" -> ForgeKind.GITLAB
        "gitea", "forgejo", "codeberg" -> ForgeKind.GITEA
        else -> null
    }

    fun validate(input: String, forge: String?): String? =
        try {
            parse(input, forge)
            null
        } catch (e: IllegalArgumentException) {
            e.message
        }

    fun parse(input: String, forge: String?): ForgeTarget {
        val text = input.trim()
        if (text.isEmpty()) throw IllegalArgumentException("Repository is required.")

        val explicitKind = parseKind(forge)
        var scheme = "https"
        var host: String? = null
        var path = text

        if (text.contains("://")) {
            val uri = try { URI(text) } catch (e: Exception) { null }
            val uriScheme = uri?.scheme?.lowercase()
            if (uri == null || uri.host == null || (uriScheme != "https" && uriScheme != "http")) {
                throw IllegalArgumentException("That is not a valid repository URL.")
            }
            scheme = uriScheme ?: "https"
            host = if (uri.port != -1) "${uri.host}:${uri.port}" else uri.host
            path = uri.rawPath.orEmpty()
        }

        var segments = path.split('/')
            .filter { it.isNotEmpty() }
            .map { Uri.decode(it) }
            .map { if (it.length > 4 && it.endsWith(".git", ignoreCase = true)) it.dropLast(4) else it }

        if (host == null && segments.size >= 3 && segments[0].contains('.')) {
            host = segments[0]
            segments = segments.drop(1)
        }

        val dash = segments.indexOf("-")
        if (dash >= 0) segments = segments.take(dash)

        if (segments.size < 2) {
            throw IllegalArgumentException("Repository must be in the form owner/repo, or a full repository URL.")
        }

        val resolvedHost: String
        var kind = explicitKind
        val givenHost = host
        if (givenHost == null) {
            if (explicitKind == null && segments.size != 2) {
                throw IllegalArgumentException("Use owner/repo for GitHub, or paste the full repository URL.")
            }
            resolvedHost = when (explicitKind) {
                ForgeKind.GITLAB -> "gitlab.com"
                ForgeKind.GITEA -> "codeberg.org"
                else -> "github.com"
            }
            if (kind == null) kind = ForgeKind.GITHUB
        } else {
            resolvedHost = givenHost
            if (kind == null) kind = kindFromHost(givenHost)
        }

        return ForgeTarget(scheme, resolvedHost, segments, kind)
    }

    fun latestRelease(http: OkHttpClient, repo: String, forge: String?): ForgeRelease {
        val target = parse(repo, forge)
        val kind = target.kind ?: detect(http, target)

        return when (kind) {
            ForgeKind.GITLAB -> fetchGitLab(http, target)
            ForgeKind.GITEA -> fetchGitHubStyle(
                http, "${target.baseUrl}/api/v1/repos/${escapedPath(target, kind)}/releases/latest"
            )
            ForgeKind.GITHUB -> fetchGitHubStyle(
                http, "${githubApiBase(target)}/repos/${escapedPath(target, kind)}/releases/latest"
            )
        }
    }

    private fun kindFromHost(host: String): ForgeKind? {
        val h = host.substringBefore(':').lowercase()
        return when {
            h == "github.com" || h == "www.github.com" -> ForgeKind.GITHUB
            h == "gitlab.com" || h.startsWith("gitlab.") -> ForgeKind.GITLAB
            h == "codeberg.org" || h.startsWith("gitea.") || h.startsWith("forgejo.") || h.startsWith("codeberg.") ->
                ForgeKind.GITEA
            else -> null
        }
    }

    private fun githubApiBase(target: ForgeTarget): String =
        if (kindFromHost(target.host) == ForgeKind.GITHUB) "https://api.github.com"
        else "${target.baseUrl}/api/v3"

    private fun escapedPath(target: ForgeTarget, kind: ForgeKind): String =
        target.projectPath(kind).split('/').joinToString("/") { Uri.encode(it) }

    private fun fetchGitHubStyle(http: OkHttpClient, url: String): ForgeRelease {
        val root = JSONObject(get(http, url))
        val tag = root.str("tag_name") ?: ""
        val arr = root.optJSONArray("assets") ?: JSONArray()

        val assets = mutableListOf<ForgeAsset>()
        for (i in 0 until arr.length()) {
            val asset = arr.optJSONObject(i) ?: continue
            val name = asset.str("name") ?: continue
            val link = asset.str("browser_download_url") ?: continue
            assets.add(ForgeAsset(name, name, link))
        }
        return ForgeRelease(tag, assets)
    }

    private fun fetchGitLab(http: OkHttpClient, target: ForgeTarget): ForgeRelease {
        val project = Uri.encode(target.projectPath(ForgeKind.GITLAB))
        val releases = JSONArray(get(http, "${target.baseUrl}/api/v4/projects/$project/releases?per_page=1"))
        if (releases.length() == 0) throw IOException("No releases found for this project.")

        val release = releases.getJSONObject(0)
        val tag = release.str("tag_name") ?: ""
        val links = release.optJSONObject("assets")?.optJSONArray("links") ?: JSONArray()

        val assets = mutableListOf<ForgeAsset>()
        for (i in 0 until links.length()) {
            val link = links.optJSONObject(i) ?: continue
            val label = link.str("name")
            val href = link.str("direct_asset_url") ?: link.str("url") ?: continue
            val file = fileNameFromUrl(href) ?: safeFileName(label ?: "") ?: continue
            assets.add(ForgeAsset(label ?: file, file, href))
        }
        return ForgeRelease(tag, assets)
    }

    private fun detect(http: OkHttpClient, target: ForgeTarget): ForgeKind {
        detected[target.host]?.let { return it }

        var found: ForgeKind? = null

        val gitea = probe(http, "${target.baseUrl}/api/v1/version")
        if (gitea != null && gitea.first == 200 && gitea.second?.has("version") == true) {
            found = ForgeKind.GITEA
        } else {
            val gitlab = probe(http, "${target.baseUrl}/api/v4/version")
            val body = gitlab?.second
            if (gitlab != null && (gitlab.first == 200 || gitlab.first == 401) &&
                body != null && (body.has("version") || body.has("message"))
            ) {
                found = ForgeKind.GITLAB
            }
        }

        val kind = found ?: throw IOException(
            "Could not detect which git forge runs at ${target.host}. " +
                "Remove this source and add it again with the forge type selected."
        )
        detected[target.host] = kind
        return kind
    }

    private fun probe(http: OkHttpClient, url: String): Pair<Int, JSONObject?>? =
        try {
            http.newCall(Request.Builder().url(url).build()).execute().use { resp ->
                val body = try {
                    JSONObject(resp.body?.string().orEmpty())
                } catch (e: JSONException) {
                    null
                }
                resp.code to body
            }
        } catch (e: IOException) {
            null
        }

    private fun get(http: OkHttpClient, url: String): String =
        http.newCall(Request.Builder().url(url).build()).execute().use { resp ->
            if (!resp.isSuccessful) throw IOException("HTTP ${resp.code}")
            resp.body?.string() ?: throw IOException("Empty response")
        }

    private fun JSONObject.str(key: String): String? =
        if (isNull(key)) null else optString(key).ifEmpty { null }

    private fun fileNameFromUrl(url: String): String? {
        val rawPath = try { URI(url).rawPath } catch (e: Exception) { null }
        val path = rawPath ?: return null
        return safeFileName(Uri.decode(path.trimEnd('/').substringAfterLast('/')))
    }

    private fun safeFileName(name: String): String? =
        name.replace(Regex("[\\\\/:*?\"<>|\\u0000]"), "_").trim().ifEmpty { null }
}
