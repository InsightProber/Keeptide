import XCTest
@testable import Keeptide

/// Text that looks like it holds a credential, by the shapes of common keys, tokens and private keys, an authorization
/// header, and a password written into a link. Each key here is synthetic, made to a shape from pieces, so that nothing
/// that scans the source takes it for a real one.
final class SuspectedSecretTests: XCTestCase {
    private func repeated(_ piece: String, _ count: Int) -> String {
        String(repeating: piece, count: count)
    }

    private func base64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    func testTheShapesOfCommonKeysAndTokensAreFound() {
        let secrets = [
            "sk-" + "ant-api03-" + repeated("a", 40),
            "export OPENAI_API_KEY=" + "sk-" + "proj-" + repeated("B", 40),
            "sk-" + "svcacct-" + repeated("Q", 30),
            "sk-" + "or-v1-" + repeated("0f", 32),
            "sk-" + repeated("c1", 20),
            "x" + "ai-" + repeated("H", 24),
            "GROQ_API_KEY=" + "gs" + "k_" + repeated("i", 24),
            "h" + "f_" + repeated("J", 34),
            "token: " + "gh" + "p_" + repeated("D", 36),
            "gh" + "o_" + repeated("k", 36),
            "gh" + "u_" + repeated("k", 36),
            "gh" + "s_" + repeated("k", 36),
            "gh" + "r_" + repeated("k", 36),
            "github" + "_pat_" + repeated("e", 30),
            "gl" + "pat-" + repeated("m", 20),
            "npm" + "_" + repeated("N1", 18),
            "pypi-" + "AgEIcHlwaS5vcmc" + repeated("p", 60),
            "GOCSPX" + "-" + repeated("g", 28),
            "key id " + "AK" + "IA" + "ABCDEFGHIJKLMNOP",
            "AS" + "IA" + "QRSTUVWXYZ234567",
            "aws_secret_access_key = " + repeated("n0/+", 10),
            "{\"aws_secret_access_key\": \"" + repeated("n0/+", 10) + "\"}",
            "\"SecretAccessKey\": \"" + repeated("Ab9/", 10) + "\",",
            "aws-secret-access-key: " + repeated("n0/+", 10),
            "AccountName=demo;" + "AccountKey=" + repeated("A", 86) + "==;EndpointSuffix=core.windows.net",
            "AI" + "za" + repeated("f", 35),
            "xo" + "xb-" + "1234567890-abcdef",
            "xo" + "xp-" + "12345678-87654321-abcdefgh",
            "xo" + "xc-" + "12345678-87654321-abcdefgh",
            "xo" + "xe.xoxp-1-" + repeated("M0", 12),
            "xo" + "xe-1-" + repeated("My", 12),
            "xa" + "pp-1-" + repeated("A1", 12),
            "sk" + "_live_" + repeated("g", 24),
            "rk" + "_live_" + repeated("p", 24),
            "-----BEGIN RSA " + "PRIVATE KEY-----\nMIIE",
            "-----BEGIN OPENSSH " + "PRIVATE KEY-----",
            "-----BEGIN ENCRYPTED " + "PRIVATE KEY-----",
            "-----BEGIN " + "PRIVATE KEY-----",
            "-----BEGIN PGP " + "PRIVATE KEY BLOCK-----",
            "Authorization: Bearer " + "eyJ" + "hbGciOiJIUzI1NiJ9." + "eyJ" + "zdWIiOiIxMjM0NTY3ODkwIn0."
                + repeated("c2ln", 4),
            "curl -H 'Authorization: Bearer " + repeated("t0K", 8) + "' https://example.com",
            "authorization: Basic " + base64("reader:" + "hunter22"),
            // As "Copy as fetch", JSON, Python and PowerShell write a header, and a proxy's.
            "\"authorization\": \"Bearer " + repeated("t0K", 8) + "\"",
            "{\"Authorization\": \"Bearer " + repeated("aB", 10) + "\"}",
            "{'Authorization': 'Token " + repeated("x9", 10) + "'}",
            "\"authorization\"=\"Bearer " + repeated("Q1w", 7) + "\"",
            "Proxy-Authorization: Basic " + base64("reader:" + "hunter22"),
            "AGE-SECRET" + "-KEY-1" + repeated("Q", 58),
            "PuTTY-User" + "-Key-File-3: ssh-ed25519",
        ]
        for text in secrets {
            XCTAssertTrue(SuspectedSecret.isLikely(in: text), text)
        }
    }

    func testAPasswordWrittenIntoALinkIsFound() {
        let links = [
            "DATABASE_URL=postgres://admin:" + "S3cret" + "@db.example.com/prod",
            "https://reader:" + "hunter2" + "@example.com/feed",
            // A user may be left out, as Redis's links often do, and a password may be written with escapes.
            "redis://:" + "p4ssw0rd" + "@redis.example.com:6379/0",
            "https://reader:p%40ss" + "@example.com",
            "amqp://guest:" + "guest" + "@localhost:5672//",
            "用http://admin:" + "S3cret" + "@10.0.0.5连接",
        ]
        for text in links {
            XCTAssertTrue(SuspectedSecret.isLikely(in: text), text)
        }
    }

    func testAPrivateKeyInBase64IsFoundWhereverBase64FallsOnIt() {
        // The kinds shift where "PRIVATE KEY" falls in base64's groups of three, so each of the three ways is read.
        for kind in ["", "RSA ", "EC ", "DSA ", "OPENSSH ", "ENCRYPTED "] {
            let encoded = base64("-----BEGIN " + kind + "PRIVATE" + " KEY-----\nMIIE")
            XCTAssertTrue(SuspectedSecret.isLikely(in: "client-key-data: " + encoded), kind)
        }
        // Behind another block, as openssl writes an EC key with its parameters.
        XCTAssertTrue(SuspectedSecret.isLikely(in: base64("-----BEGIN EC PARAMETERS-----\nBggqhkjOPQMBBw==\n"
                + "-----END EC PARAMETERS-----\n-----BEGIN EC " + "PRIVATE KEY-----\nMHcC")))
        XCTAssertFalse(SuspectedSecret.isLikely(in: "certificate-authority-data: "
            + base64("-----BEGIN CERTIFICATE-----\n")))
        XCTAssertFalse(SuspectedSecret.isLikely(in: base64("-----BEGIN PUBLIC KEY-----\n")))
    }

    func testOrdinaryTextIsntTakenForOne() {
        let ordinary = [
            "Quarterly plan for the Asia team",
            "risk-assessment and sk-learn notes",
            "ASIA PACIFIC SALES 2026",
            "-----BEGIN PUBLIC KEY-----",
            "-----BEGIN CERTIFICATE-----",
            "eyJ is how a JSON object starts in base64",
            "Use the sk- prefix for keys",
            "sk-" + repeated("x", 19),
            "ghp_short",
            "hf_short and glpat-short",
            "npm_short and GOCSPX-short",
            "xoxo-gossip-girl-recap",
            "xoxo-2024-festival-lineup",
            "aws_secret_access_key: <your-secret>",
            "mysecret_access_key = " + repeated("n0/+", 10),
            // A slug or a file name that begins "sk-".
            "https://www.example-news.com/technology/sk-hynix-posts-record-quarterly-profit-2026-10-24/",
            "sk-hynix-q3-2026-earnings-call-transcript.pdf",
            "https://github.com/someone/sk-learn-tutorials-for-beginners",
            // A placeholder for a token.
            "Authorization: Bearer YOUR_API_KEY",
            "Authorization: Bearer $TOKEN",
            "Authorization: Bearer <token>",
            "Authorization: Bearer " + repeated("x", 24),
            "Authorization: Bearer YOUR-ACCESS-TOKEN-HERE",
            "Authorization: Bearer your.access.token.here",
            "Authorization: Bearer token-authentication-flow",
            "Authorization: Basic responsibilities include reviewing",
            "Translate the user's text into French.",
            "",
        ]
        for text in ordinary {
            XCTAssertFalse(SuspectedSecret.isLikely(in: text), text)
        }
    }

    func testALinkWithoutAPasswordIsntTakenForOne() {
        let ordinary = [
            "https://example.com:8080/path",
            "https://reader@example.com/feed",
            "https://example.com:8443/@team/post",
            "ssh://git@example.com:22/repo.git",
            "git@example.com:team/repo.git",
            "mailto:someone@example.com",
            "Meet at 10:30 by the office@home sign",
            // A link in a sentence, a list or a record doesn't run on to an address after it.
            "登录地址http://10.0.0.5:8080，用户名和密码见邮件，有问题联系ops@example.com",
            "打开http://localhost:3000，然后用test@example.com登录",
            "官网https://example.com联系方式:support@example.com",
            "詳細はhttps://example.com:443をご覧ください。お問い合わせ:info@example.com",
            "{\"name\":\"Jane\",\"url\":\"https://jane.example\",\"email\":\"jane@example.com\"}",
            "Alice,http://alice.example:8080,alice@example.com",
            // A template's user and password aren't one.
            "postgres://${POSTGRES_USER}:${POSTGRES_PASSWORD}@db:5432/app",
            "mongodb+srv://<username>:<password>@cluster0.example.net/",
            "f\"postgresql://{user}:{password}@{host}/{db}\"",
        ]
        for text in ordinary {
            XCTAssertFalse(SuspectedSecret.isLikely(in: text), text)
        }
    }

    func testAKeyInTheMiddleOfAWordIsntOne() {
        // A shape run on from a longer word is part of that word.
        XCTAssertFalse(SuspectedSecret.isLikely(in: "ask-" + repeated("x", 30)))
        XCTAssertFalse(SuspectedSecret.isLikely(in: "_sk-" + repeated("x", 30)))
        XCTAssertFalse(SuspectedSecret.isLikely(in: "-sk-" + repeated("x", 30)))
        XCTAssertFalse(SuspectedSecret.isLikely(in: "MAKIA" + "ABCDEFGHIJKLMNOP"))
        XCTAssertFalse(SuspectedSecret.isLikely(in: "xxai-" + repeated("H", 24)))
        // Nor one that runs on into a longer one: an AWS key's identifier is twenty characters.
        XCTAssertFalse(SuspectedSecret.isLikely(in: "AK" + "IA" + "ABCDEFGHIJKLMNOPQRST"))
    }

    func testAKeyThatRunsOnIsFound() {
        // However long a key's shape runs on, it is a key, and is found without reading all of it.
        for start in ["sk-", "sk-" + "ant-", "xai-", "gs" + "k_", "hf_", "ghp_", "glpat-", "npm_", "xoxb-12345-",
                      "sk" + "_live_"] {
            let started = ContinuousClock.now
            XCTAssertTrue(SuspectedSecret.isLikely(in: " " + start + repeated("a1", 150_000)), start)
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), start)
        }
    }

    func testAKeyAfterLongTextIsFoundInTimeInProportionToItsLength() {
        // Text made to keep each shape trying and failing: near misses over and over, long runs after the start of a
        // shape, and a header of many words that never reaches "PRIVATE KEY". Read a way that kept a place to come back
        // to for each character, it would be given up on before the key at its end.
        let key = " sk-" + "ant-api03-" + repeated("q", 40)
        let nearMisses = "word sk-short eyJabcdefghij.eyJ a://reader:secret -----BEGIN RSA PUBLIC KEY----- "
            + base64("-----BEGIN PUBLIC KEY-----\n") + " https://example.com:8080/a "
        let texts = [
            "near misses": repeated(nearMisses, 1_000_000 / nearMisses.utf8.count + 1),
            "a run after eyJ": " eyJ" + repeated("a", 300_000),
            "a run of dots after eyJ": " eyJ" + repeated("abcdefghij.", 30_000),
            "a run after a Slack token's start": " xoxb-" + repeated("1", 300_000),
            "a run after a link's scheme": " a://" + repeated("b", 300_000),
            "a header of many words": " -----BEGIN " + repeated("AB ", 100_000),
        ]
        for (name, text) in texts {
            XCTAssertFalse(SuspectedSecret.isLikely(in: text), name)
            let started = ContinuousClock.now
            XCTAssertTrue(SuspectedSecret.isLikely(in: text + key), name)
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), name)
        }
    }
}
