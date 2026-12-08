import Foundation

/// Whether text looks like it holds a credential, told on this Mac without sending anything: by the shapes of common
/// API keys, access tokens and private keys, an authorization header, and a password written into a link. Text that
/// does is asked about every time it would go to a cloud model, whatever was answered before. A key whose shape runs on
/// from a longer word is part of that word, not a key.
///
/// Every shape is read in one pass, in time in proportion to the text's length. The engine keeps a place to come back to
/// for each character a run may have beyond its least length, and gives up, as if nothing were found, once a long run
/// fills its room for them; so no run here is written that way. A shape that needs nothing after a run stops at its
/// least length, and one that does reads the rest of the run as one repetition, which keeps one place for all of it.
enum SuspectedSecret {
    private static let shapes: NSRegularExpression = {
        let keys: [String] = [
            // Anthropic's and OpenAI's keys, OpenRouter's, and other keys written as OpenAI's first were: letters and
            // digits, without the dashes of a word that happens to begin "sk-".
            #"sk-(?:(?:ant|proj|svcacct|admin|or-v1)-[A-Za-z0-9_\-]{20}|[A-Za-z0-9]{20})"#,
            // Other AI providers' keys: xAI's, Groq's and Hugging Face's.
            #"xai-[A-Za-z0-9]{20}"#, #"gsk_[A-Za-z0-9]{20}"#, #"hf_[A-Za-z0-9]{30}"#,
            // GitHub's and GitLab's tokens.
            #"gh[pousr]_[A-Za-z0-9]{30}"#, #"github_pat_[A-Za-z0-9_]{22}"#, #"glpat-[A-Za-z0-9_\-]{20}"#,
            // npm's and PyPI's tokens, and a Google OAuth client's secret.
            #"npm_[A-Za-z0-9]{36}"#, #"pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_\-]{50}"#, #"GOCSPX-[A-Za-z0-9_\-]{28}"#,
            // An AWS access key's identifier, and a secret access key named as one, as the AWS CLI's files and its
            // JSON name it, and as other tools do.
            #"(?:AKIA|ASIA)[0-9A-Z]{16}(?![0-9A-Za-z])"#,
            #"(?i:(?:aws[_\-]?)?secret[_\-]?access[_\-]?key)["']?[ \t]*[:=][ \t]*["']?[A-Za-z0-9/+]{40}"#,
            // An Azure storage account's key, as its connection string holds it.
            #"AccountKey=[A-Za-z0-9+/]{86}=="#,
            // A Google API key.
            #"AIza[0-9A-Za-z_\-]{35}"#,
            // Slack's tokens, which go on in digits, its rotating tokens, and its app tokens.
            #"xox[abposrc]-[0-9]{5}[0-9]*-[0-9A-Za-z\-]{5}"#, #"xoxe(?:\.xox[bp])?-[0-9]-[A-Za-z0-9]{20}"#,
            #"xapp-[0-9]-[A-Za-z0-9\-]{20}"#,
            // Stripe's live keys.
            #"(?:sk|rk)_live_[0-9A-Za-z]{20}"#,
            // A JSON Web Token: a header and claims, each a JSON object in base64url, then a signature.
            #"eyJ[A-Za-z0-9_\-]{8}[A-Za-z0-9_\-]*\.eyJ[A-Za-z0-9_\-]{8}[A-Za-z0-9_\-]*\.[A-Za-z0-9_\-]{8}"#,
            // An HTTP request's credentials, as "Copy as cURL" and "Copy as fetch" write them and as code sets them:
            // sixteen characters or more with a digit, or with both capitals and small letters, as a placeholder seldom
            // has.
            #"(?i:(?:proxy-)?authorization)["']?[ \t]*[:=][ \t]*["']?(?i:bearer|basic|token)[ \t]+"#
                + #"(?=[A-Za-z._~+/=\-]{0,64}[0-9]|[a-z._~+/=\-]{0,64}[A-Z][A-Z0-9._~+/=\-]{0,64}[a-z]"#
                + #"|[A-Z._~+/=\-]{0,64}[a-z][a-z0-9._~+/=\-]{0,64}[A-Z])[A-Za-z0-9._~+/=\-]{16}"#,
            // An age secret key, and a PuTTY key file.
            #"AGE-SECRET-KEY-1[0-9A-Z]{58}"#, #"PuTTY-User-Key-File-[0-9]"#,
        ]
        let pattern = #"(?<![A-Za-z0-9_\-])(?:"# + keys.joined(separator: "|") + ")"
            // A private key's header as PEM or PGP writes it.
            + #"|-----BEGIN (?:[A-Z0-9]+ ){0,3}PRIVATE KEY(?: BLOCK)?-----"#
            // "PRIVATE KEY" in base64, in each of the three ways base64 can fall on it, as a kubeconfig holds a key.
            + #"|UFJJVkFURSBLRV|BSSVZBVEUgS0VZ|QUklWQVRFIEtFW"#
            // A password written into a link, before its host: a scheme, a user, perhaps none, then the password, in
            // the characters a link's user and password are written in. Punctuation outside them, such as a comma or a
            // brace, ends the link, so that a link in a sentence, a list or a template doesn't run on to an address.
            + #"|(?<![A-Za-z0-9+.\-])[A-Za-z][A-Za-z0-9+.\-]{0,30}://"#
            + #"[A-Za-z0-9._~%!$&'()*+;=\-]{0,256}:[A-Za-z0-9._~%!$&'()*+;=:\-]{1,256}@"#
        // The pattern is fixed: one that didn't compile would be a mistake in it, which the tests find.
        return try! NSRegularExpression(pattern: pattern)
    }()

    static func isLikely(in text: String) -> Bool {
        shapes.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
