import Testing
import Foundation
@testable import MenuCore

@Test func claudeStatus() {
    let c = Account.claude
    guard case .signedIn(let e?) = c.parse(#"{"loggedIn": true, "loginExpiresAt": "2027-01-25T07:45:28.839Z"}"#, exit: 0) else { Issue.record("not signed in"); return }
    #expect(abs(e.timeIntervalSince1970 - 1_800_863_128.839) < 0.01)
    #expect(c.parse(#"{"loggedIn": true}"#, exit: 0) == .signedIn(expires: nil))
    #expect(c.parse(#"{"loggedIn": false, "loginExpiresAt": null}"#, exit: 1) == .signedOut)
    for s in ["", "error: network", #"{"other": 1}"#, "}{"] { #expect(c.parse(s, exit: 1).exitCode == 1) }
}

@Test func codexStatus() {
    #expect(Account.codex.parse("Logged in using ChatGPT\n", exit: 0) == .signedIn(expires: nil))
    #expect(Account.codex.parse("Not logged in\n", exit: 1) == .signedOut)
    #expect(Account.codex.parse("Error loading config\n", exit: 1).exitCode == 1)
    #expect(AccountState.signedOut.exitCode == 77 && AccountState.signedIn(expires: nil).exitCode == 0)
}

@Test func expiryWarning() {
    let now = Date(timeIntervalSince1970: 1_000_000), day = 86400.0
    #expect(AccountState.signedIn(expires: now + 4 * day).expiring(now: now) == nil)
    #expect(AccountState.signedIn(expires: now + 2 * day).expiring(now: now) == now + 2 * day)
    #expect(AccountState.signedIn(expires: nil).expiring(now: now) == nil && AccountState.signedOut.expiring(now: now) == nil)
}

@Test func inheritedCredentialsAreRemoved() {
    let e = Account.cleaned(["ANTHROPIC_API_KEY": "x", "CLAUDE_CODE_USE_BEDROCK": "1", "CLAUDE_CODE_OAUTH_TOKEN": "x",
                             "CODEX_API_KEY": "x", "PATH": "/bin", "CLAUDE_CONFIG_DIR": "/c"])
    #expect(e == ["PATH": "/bin", "CLAUDE_CONFIG_DIR": "/c"])
}

@Test func loginOutput() {
    let codex = AccountLogin.plain("1. Open\n   \u{1B}[94mhttps://auth.openai.com/codex/device\u{1B}[0m\n2. Enter \u{1B}[90m(expires in 15 minutes)\u{1B}[0m\n \u{1B}[94mAB1C-D2EFG\u{1B}[0m")
    #expect(AccountLogin.url(codex) == "https://auth.openai.com/codex/device" && AccountLogin.code(codex) == "AB1C-D2EFG")
    #expect(AccountLogin.url("visit https://claude.ai/oauth/authorize?x=1\nPaste") == "https://claude.ai/oauth/authorize?x=1")
    #expect(AccountLogin.url("see https://notclaude.ai/x or https://claude.ai.evil.test/") == nil)
    #expect(AccountLogin.reason("Paste code here if prompted > Couldn't log in: bad code\n\n") == "Couldn't log in: bad code")
    #expect(AccountLogin.reason("visit https://claude.ai/x") == "sign-in did not finish")
}

@Test func accountRoutesAndNeeds() {
    #expect(Homepage.route(method: "POST", path: "/api/accounts/claude/login") == .account(.claude, .login))
    #expect(Homepage.route(method: "GET", path: "/api/accounts/claude/login") == nil)
    #expect(Homepage.route(method: "POST", path: "/api/accounts/gemini/login") == nil)
    let s = ModuleStatus.parse(Data(#"{"heartbeat": 1, "state": "error", "needs": ["claude"]}"#.utf8))
    #expect(s?.needs == ["claude"])
}
