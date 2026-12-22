import XCTest
import Testing
@testable import SiphonCore

final class LogSanitizerTests: XCTestCase {
    func testJSONSecretsMayContainOppositeQuotesAndEscapedDelimiters() {
        let input = #"{"token":"it's a \"private\" token", "password":'say "hello"', "note":"visible"}"#
        let sanitized = LogSanitizer.sanitizeDiagnosticText(input)
        XCTAssertFalse(sanitized.contains("private"))
        XCTAssertFalse(sanitized.contains("hello"))
        XCTAssertTrue(sanitized.contains("visible"))
    }

    func testTailDropsAnIncompleteUTF8LineWhenReadingFromAnOffset() throws {
        let data = Data("prefix 😀 cut here\ncomplete 🚀\nlast line\n".utf8)
        let offset = try XCTUnwrap(data.firstIndex(of: 0xF0)) + 1
        let tail = data[offset...]
        XCTAssertEqual(LogSanitizer.extractTailLines(from: tail, maxEntries: 1000, discardFirstLine: true), ["complete 🚀", "last line"])
        XCTAssertEqual(LogSanitizer.extractTailLines(from: Data("partial only".utf8), maxEntries: 1000, discardFirstLine: true), [])
    }

    func testSanitizeAuthorizationHeaders() {
        let raw = "Request outgoing: Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.xyz.123\nHeader 2: Authorization: Key secret_auth_key_98765!@#\nHeader 3: Authorization: CustomScheme token_with_spaces_and_special_chars\nDone"
        let sanitized = LogSanitizer.sanitizeLogContentForExport(raw)
        XCTAssertFalse(sanitized.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"))
        XCTAssertFalse(sanitized.contains("secret_auth_key_98765"))
        XCTAssertFalse(sanitized.contains("token_with_spaces_and_special_chars"))
        XCTAssertTrue(sanitized.contains("Authorization: <REDACTED_AUTH>"))
    }

    func testSanitizeCookieHeaders() {
        let raw = "Sending request with Cookie: SID=super_secret_cookie; HSID=top_secret_auth\nResponse: Set-Cookie: SESSION=response_secret_cookie; Path=/\nEnd"
        let sanitized = LogSanitizer.sanitizeLogContentForExport(raw)
        XCTAssertFalse(sanitized.contains("super_secret_cookie"))
        XCTAssertFalse(sanitized.contains("response_secret_cookie"))
        XCTAssertTrue(sanitized.contains("<REDACTED_COOKIES>"))
    }

    func testSanitizeApiKeyHeaders() {
        let raw = "Sending request with X-API-Key: secret_key_12345 and X-Auth-Token: secret_token_67890\nEnd"
        let sanitized = LogSanitizer.sanitizeLogContentForExport(raw)
        XCTAssertFalse(sanitized.contains("secret_key_12345"))
        XCTAssertFalse(sanitized.contains("secret_token_67890"))
        XCTAssertTrue(sanitized.contains("X-API-Key: <REDACTED_KEY>"))
        XCTAssertTrue(sanitized.contains("X-Auth-Token: <REDACTED_KEY>"))
    }

    func testSanitizeQuerySecrets() {
        let raw = "Fetching https://api.service.com/stream?token=secret_stream_token_123&quality=1080p&key=api_key_456&access_token=secret_jwt_789&session=sess_abc_123"
        let sanitized = LogSanitizer.sanitizeLogContentForExport(raw)
        XCTAssertFalse(sanitized.contains("secret_stream_token_123"))
        XCTAssertFalse(sanitized.contains("api_key_456"))
        XCTAssertFalse(sanitized.contains("secret_jwt_789"))
        XCTAssertFalse(sanitized.contains("sess_abc_123"))
        XCTAssertTrue(sanitized.contains("token=<REDACTED>"))
        XCTAssertTrue(sanitized.contains("key=<REDACTED>"))
        XCTAssertTrue(sanitized.contains("access_token=<REDACTED>"))
        XCTAssertTrue(sanitized.contains("session=<REDACTED>"))
        XCTAssertTrue(sanitized.contains("quality=1080p"))
    }

    func testSanitizeLoginWithTokenCommandFlag() {
        let args = ["yt-dlp", "--login-with-token", "secret_user_login_token_12345", "https://example.com/video"]
        let sanitized = LogSanitizer.sanitizeCommandForLog(args)
        XCTAssertFalse(sanitized.contains("secret_user_login_token_12345"))
        XCTAssertTrue(sanitized.contains("--login-with-token \"<TOKEN>\""))
    }

    func testSanitizeExtractorArgsCommandFlag() {
        let args = ["yt-dlp", "--extractor-args", "generic:fragment_query=check=secret_token_12345", "https://example.com/video"]
        let sanitized = LogSanitizer.sanitizeCommandForLog(args)
        XCTAssertFalse(sanitized.contains("secret_token_12345"))
        XCTAssertTrue(sanitized.contains("--extractor-args \"<ARGS_REDACTED>\""))
    }

    func testSanitizeProxyAuthAndConfigFileCommandFlags() {
        let args = [
            "yt-dlp",
            "--proxy-user", "proxy_user_123",
            "--proxy-password", "proxy_pass_456",
            "--user", "user_789",
            "--netrc-location", "/Users/secret/netrc",
            "--config-location", "/Users/secret/config",
            "--client-certificate-key-password", "cert_key_pass_321",
            "https://example.com/video"
        ]
        let sanitized = LogSanitizer.sanitizeCommandForLog(args)
        XCTAssertFalse(sanitized.contains("proxy_user_123"))
        XCTAssertFalse(sanitized.contains("proxy_pass_456"))
        XCTAssertFalse(sanitized.contains("user_789"))
        XCTAssertFalse(sanitized.contains("cert_key_pass_321"))
        XCTAssertFalse(sanitized.contains("/Users/secret/netrc"))
        XCTAssertFalse(sanitized.contains("/Users/secret/config"))
        XCTAssertTrue(sanitized.contains("--proxy-user \"<USERNAME>\""))
        XCTAssertTrue(sanitized.contains("--proxy-password \"<PASSWORD>\""))
        XCTAssertTrue(sanitized.contains("--user \"<USERNAME>\""))
        XCTAssertTrue(sanitized.contains("--netrc-location \"<LOCATION_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--config-location \"<LOCATION_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--client-certificate-key-password \"<PASSWORD>\""))
    }

    func testSanitizeAttachedShortCommandFlags() {
        let args = ["yt-dlp", "-pMySecretPass", "-uAdminUser", "-2Token123456", "-bHelium", "-HCookie: secret=123", "https://example.com/video"]
        let sanitized = LogSanitizer.sanitizeCommandForLog(args)
        XCTAssertFalse(sanitized.contains("MySecretPass"))
        XCTAssertFalse(sanitized.contains("AdminUser"))
        XCTAssertFalse(sanitized.contains("Token123456"))
        XCTAssertFalse(sanitized.contains("Helium"))
        XCTAssertFalse(sanitized.contains("secret=123"))
        XCTAssertTrue(sanitized.contains("-p\"<PASSWORD>\""))
        XCTAssertTrue(sanitized.contains("-u\"<USERNAME>\""))
        XCTAssertTrue(sanitized.contains("-2\"<2FACTOR>\""))
        XCTAssertTrue(sanitized.contains("-b\"<BROWSER>\""))
        XCTAssertTrue(sanitized.contains("-H\"<REDACTED_HEADER>\""))
    }

    func testSanitizeQuotedAndFlagPrefixedURLsInCommand() {
        let args = [
            "yt-dlp",
            "\"https://example.com/video?token=secret_query_param_123\"",
            "--url=https://example.com/stream?secret_key=abc456"
        ]
        let sanitized = LogSanitizer.sanitizeCommandForLog(args)
        XCTAssertFalse(sanitized.contains("secret_query_param_123"))
        XCTAssertFalse(sanitized.contains("secret_key=abc456"))
        XCTAssertTrue(sanitized.contains("\"https://example.com/video\""))
        XCTAssertTrue(sanitized.contains("--url=https://example.com/stream"))
    }

    func testSanitizeCommandStartsAtOuterURL() {
        for scheme in ["http", "https", "socks4", "socks4a", "socks5", "socks5h"] {
            for nestedScheme in ["http", "https"] {
                let url = "\(scheme)://user:SECRET@example.com/video?token=SECRET&next=\(nestedScheme)://nested.example.com/"
                let sanitized = LogSanitizer.sanitizeCommandForLog(["yt-dlp", "--url=\(url)"])
                XCTAssertFalse(sanitized.contains("SECRET"), "\(scheme) with nested \(nestedScheme)")
                XCTAssertEqual(sanitized, "yt-dlp --url=\(scheme)://example.com/video")
            }
        }
    }

    func testSanitizeCommandRecognizesUppercaseSchemes() {
        for scheme in ["HTTP", "HTTPS", "SOCKS4", "SOCKS4A", "SOCKS5", "SOCKS5H"] {
            let url = "\(scheme)://user:SECRET@example.com/video?token=SECRET#SECRET"
            let sanitized = LogSanitizer.sanitizeCommandForLog(["yt-dlp", url])
            XCTAssertFalse(sanitized.contains("SECRET"), scheme)
            XCTAssertTrue(sanitized.contains("example.com/video"), scheme)
        }
    }

    func testSanitizeDiagnosticTextRedactsSocksURLs() {
        let diagnostic = "Connecting via socks5://secret_user:secret_pass@example.com:1080/stream?token=secret123"
        let sanitized = LogSanitizer.sanitizeDiagnosticText(diagnostic)
        XCTAssertFalse(sanitized.contains("secret_user"))
        XCTAssertFalse(sanitized.contains("secret_pass"))
        XCTAssertFalse(sanitized.contains("secret123"))
        XCTAssertTrue(sanitized.contains("socks5://example.com:1080/stream"))
    }

    func testSanitizeGeoProxyAndExecBeforeDownloadCommandFlags() {
        let args = [
            "yt-dlp",
            "--geo-verification-proxy", "http://user:secretpass@1.2.3.4:8080",
            "--exec-before-download", "echo secret_token_123",
            "--proxy=socks5://proxyuser:proxypass@5.6.7.8:1080"
        ]
        let sanitized = LogSanitizer.sanitizeCommandForLog(args)
        XCTAssertFalse(sanitized.contains("secretpass"))
        XCTAssertFalse(sanitized.contains("secret_token_123"))
        XCTAssertFalse(sanitized.contains("proxypass"))
        XCTAssertTrue(sanitized.contains("--geo-verification-proxy \"<PROXY_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--exec-before-download \"<EXEC_REDACTED>\""))
        XCTAssertTrue(sanitized.contains("--proxy=\"<PROXY_REDACTED>\""))
    }

    func testSanitizeLocalUserHomePaths() {
        let raw = "File saved to /Users/secret_developer_name/Library/Application Support/Siphon/download.mp4"
        let sanitized = LogSanitizer.sanitizeLogContentForExport(raw)
        XCTAssertFalse(sanitized.contains("/Users/secret_developer_name/"))
        XCTAssertTrue(sanitized.contains("/Users/<USER>/"))
    }
}

@Suite struct LogSanitizerSecretKeyTests {
    @Test func uppercaseSchemeURLsDropCredentials() {
        let output = LogSanitizer.sanitizeDiagnosticText("Failed: HTTPS://user:hunter2@example.com/v?x=abc123")
        #expect(!output.contains("hunter2"))
        #expect(!output.contains("abc123"))
    }

    @Test func jsonKeysEndingInASecretWordAreRedacted() {
        let input = #"{"refresh_token":"r-secret","accessToken":"a-secret","X-Amz-Credential":"c-secret","author":"visible"} credential=d-secret"#
        let sanitized = LogSanitizer.sanitizeDiagnosticText(input)
        for secret in ["r-secret", "a-secret", "c-secret", "d-secret"] {
            #expect(!sanitized.contains(secret))
        }
        #expect(sanitized.contains("visible"))
    }

    @Test func unparseableURLsDropCredentials() {
        let raw = "https://admin:hunter2@bad host/v/stream?token=secret123#frag"
        let sanitizedURL = LogSanitizer.sanitizeURLForLog(raw)
        #expect(!sanitizedURL.contains("admin"))
        #expect(!sanitizedURL.contains("hunter2"))
        #expect(!sanitizedURL.contains("secret123"))
        #expect(!sanitizedURL.contains("frag"))
        #expect(sanitizedURL == "https://bad host/v/stream")

        let noPath = LogSanitizer.sanitizeURLForLog("socks5://user:pass@bad host:1080")
        #expect(!noPath.contains("user"))
        #expect(!noPath.contains("pass"))
        #expect(noPath == "socks5://bad host:1080")

        let diagnostic = LogSanitizer.sanitizeDiagnosticText("Failed: https://admin:hunter2@example.com/v?token=secret123")
        #expect(!diagnostic.contains("hunter2"))
        #expect(!diagnostic.contains("secret123"))
    }

    @Test func exportKeyHeadersRedactSchemeValues() {
        let raw = "X-Auth-Token: Bearer eyJhbGciOiJIUzI1NiJ9.payload\nX-API-Key: Basic c2VjcmV0OnBhc3M=\nDone"
        let sanitized = LogSanitizer.sanitizeLogContentForExport(raw)
        #expect(!sanitized.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!sanitized.contains("c2VjcmV0OnBhc3M="))
        #expect(sanitized.contains("X-Auth-Token: <REDACTED_KEY>"))
        #expect(sanitized.contains("X-API-Key: <REDACTED_KEY>"))
    }
}
