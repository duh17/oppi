import Foundation
import Testing
@testable import Oppi

// Fixture keys from `ssh-keygen -t ed25519` / `-t ecdsa -b 256`; fingerprints
// are what `ssh-keygen -lf` prints for them.
private let ed25519Key = SSHHostKey(
    openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICEmPT4AwDDNF/jRkCvAZ/TxlKB3mSudmbMh+spP47nX"
)
private let ecdsaKey = SSHHostKey(
    openSSH: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBGNC/9YZFMBtoEc2XPfKa/"
        + "IEllbZDt0a1jsgNwg3W7Uq9EbEvDeybBPRF88UJlDrlE7XnxW5YTsytCs72RG+fpc="
)

@Suite("SSH host key trust on first use")
struct SSHKnownHostsTests {
    private let knownHosts = SSHKnownHosts(keychain: SSHKeychain(service: "SSHKnownHostsTests.\(UUID().uuidString)"))

    @Test func firstKeyIsUnknownUntilTrustedThenAccepted() throws {
        let host = "mac-studio.tail1234.ts.net"
        #expect(try knownHosts.verdict(host: host, port: 22, presented: ed25519Key) == .unknown)
        try knownHosts.trust(ed25519Key, host: host, port: 22)
        defer { try? knownHosts.forget(host: host, port: 22) }
        #expect(try knownHosts.verdict(host: host, port: 22, presented: ed25519Key) == .trusted)
        // A fresh Keychain lookup reads the persisted trusted key.
        #expect(try knownHosts.savedKey(host: host, port: 22) == ed25519Key)
    }

    @Test func changedKeyIsRejectedAgainstTheTrustedOne() throws {
        let host = "mac-studio.tail1234.ts.net"
        try knownHosts.trust(ed25519Key, host: host, port: 22)
        defer { try? knownHosts.forget(host: host, port: 22) }
        #expect(try knownHosts.verdict(host: host, port: 22, presented: ecdsaKey) == .mismatch(saved: ed25519Key))
        // A mismatch never replaces the trusted key.
        #expect(try knownHosts.savedKey(host: host, port: 22) == ed25519Key)
    }

    @Test func dnsCaseAndRootDotNameTheSameHost() throws {
        try knownHosts.trust(ed25519Key, host: "Mac-Studio.tail1234.ts.net.", port: 22)
        defer { try? knownHosts.forget(host: "mac-studio.tail1234.ts.net", port: 22) }
        #expect(try knownHosts.verdict(host: "mac-studio.tail1234.ts.net", port: 22, presented: ecdsaKey)
            == .mismatch(saved: ed25519Key))
    }

    @Test func hostsAndPortsAreTrustedSeparately() throws {
        try knownHosts.trust(ed25519Key, host: "mac-studio", port: 22)
        defer { try? knownHosts.forget(host: "mac-studio", port: 22) }
        #expect(try knownHosts.verdict(host: "mac-mini", port: 22, presented: ed25519Key) == .unknown)
        #expect(try knownHosts.verdict(host: "mac-studio", port: 2222, presented: ed25519Key) == .unknown)
    }

    @Test func forgettingTheKeyRequiresTrustAgain() throws {
        try knownHosts.trust(ed25519Key, host: "mac-studio", port: 22)
        try knownHosts.forget(host: "mac-studio", port: 22)
        #expect(try knownHosts.verdict(host: "mac-studio", port: 22, presented: ecdsaKey) == .unknown)
    }

    @Test func fingerprintMatchesSSHKeygen() {
        #expect(ed25519Key.fingerprint == "SHA256:KngS8BrErNUxDUfE/4Re399CQhR6IQ+VhK+gZXyJS0w")
        #expect(ecdsaKey.fingerprint == "SHA256:Aq+GFp0XROK1YmQN+TBTJsStzYumXWuuXZH7anJhcxk")
        #expect(ecdsaKey.algorithm == "ecdsa-sha2-nistp256")
    }
}

@Suite("SSH setup probe parsing")
struct SSHPreflightProbeTests {
    private static func output(
        node: String = "/opt/homebrew/bin/node",
        nodeVersion: String = "v22.19.0",
        oppiNodeVersion: String = "",
        git: String = "/opt/homebrew/bin/git",
        oppi: String = "",
        tailscale: String = "/usr/local/bin/tailscale",
        oppiStatus: String? = nil,
        oppiAnswers: Bool = false,
        clt: String = "1",
        end: Bool = true
    ) -> String {
        """
        user=alex
        kernel=Darwin
        release=25.1.0
        arch=arm64
        macos=26.1
        node=\(node)
        git=\(git)
        oppi=\(oppi)
        tailscale=\(tailscale)
        node_version=\(nodeVersion)
        oppi_node_version=\(oppiNodeVersion)
        clt=\(clt)
        \(oppiStatus.map { "oppi_status=\($0)\noppi_health=\(oppiAnswers ? 1 : 0)" } ?? "")
        \(end ? "end=1" : "")
        """
    }

    private func statuses(_ report: SSHPreflightReport) -> [String: SSHPreflightCheck.Status] {
        Dictionary(uniqueKeysWithValues: report.checks.map { ($0.title, $0.status) })
    }

    @Test func macWithoutOppiOffersInstall() throws {
        let report = try SSHPreflightProbe.parse(Self.output())
        #expect(report.user == "alex")
        #expect(report.isMacOS)
        #expect(statuses(report) == [
            "System": .ok, "Node.js": .ok, "git": .ok, "Tailscale CLI": .ok, "Oppi": .installs,
        ])
        #expect(report.nextStep == .install)
        #expect(report.checks.first { $0.title == "System" }?.detail == "macOS 26.1 (arm64)")
    }

    /// The installer's plan, among login-shell noise; an empty profile means no line to add.
    @Test func profilePlanNamesTheLineOrNothing() {
        let plan = "motd\r\noppi-install: plan profile=~/.bash_profile\noppi-install: plan path=/opt/my home/.oppi/bin\n"
        #expect(SSHProfileEdit.parse(plan) == SSHProfileEdit(profile: "~/.bash_profile", path: "/opt/my home/.oppi/bin"))
        #expect(SSHProfileEdit.parse("oppi-install: plan profile=\n") == nil)
        #expect(SSHProfileEdit.parse("") == nil)
    }

    @Test func installedButStoppedOppiOffersInstallToStartIt() throws {
        let report = try SSHPreflightProbe.parse(Self.output(oppi: "/opt/homebrew/bin/oppi"))
        #expect(report.oppiPath == "/opt/homebrew/bin/oppi")
        #expect(statuses(report)["Oppi"] == .installs)
        #expect(report.nextStep == .install)
    }

    @Test func freshMacWithOnlyRemoteLoginHasAClearPathAndNoBlockers() throws {
        // sshd PATH on a new Mac: only the /usr/bin/git stub, no Command Line
        // Tools, no Node.js, no Tailscale CLI. None of it blocks Install & Start.
        let report = try SSHPreflightProbe.parse(
            Self.output(node: "", nodeVersion: "", git: "/usr/bin/git", tailscale: "", clt: "0")
        )
        #expect(statuses(report) == [
            "System": .ok, "Node.js": .installs, "git": .info, "Tailscale CLI": .info, "Oppi": .installs,
        ])
        #expect(report.nextStep == .install)
    }

    @Test func systemGitCountsOnceCommandLineToolsAreInstalled() throws {
        let report = try SSHPreflightProbe.parse(Self.output(git: "/usr/bin/git", clt: "1"))
        #expect(statuses(report)["git"] == .ok)
    }

    @Test(arguments: [
        ("v22.18.9", SSHPreflightCheck.Status.installs),
        ("v22.19.0", .ok),
        ("v22.19.0-nightly2025", .ok),
        ("v23.0.0", .ok),
        ("v20.19.4", .installs),
        ("garbage", .installs),
    ])
    func nodeVersionMustMeetServerEngines(version: String, expected: SSHPreflightCheck.Status) throws {
        let report = try SSHPreflightProbe.parse(Self.output(nodeVersion: version))
        #expect(statuses(report)["Node.js"] == expected)
    }

    @Test func oppisOwnNodeCountsWhenTheUsersIsTooOld() throws {
        let report = try SSHPreflightProbe.parse(Self.output(nodeVersion: "v20.11.0", oppiNodeVersion: "v22.20.0"))
        #expect(statuses(report)["Node.js"] == .ok)
        #expect(report.checks.first { $0.title == "Node.js" }?.detail.hasPrefix("v22.20.0") == true)
    }

    // `oppi status --json` as the server prints it: pretty-printed, wrapped in `{ok, data}`.
    private static let oppiStatusLine = #"{ "ok": true, "data": { "status": { "paired": true, "dataDir": "/Users/alex/.config/oppi", "#
        + #""server": { "host": "0.0.0.0", "port": 7749, "transport": "https", "tlsMode": "tailscale", "trustedPeers": [] } } } }"#

    @Test func macAnsweringWithTailscaleHTTPSOffersPair() throws {
        let report = try SSHPreflightProbe.parse(
            Self.output(oppi: "/opt/homebrew/bin/oppi", oppiStatus: Self.oppiStatusLine, oppiAnswers: true)
        )
        #expect(report.oppiStatus == SSHOppiStatus(json: Self.oppiStatusLine))
        #expect(report.oppiStatus?.paired == true)
        #expect(report.oppiStatus?.port == 7749)
        #expect(statuses(report)["Oppi"] == .ok)
        #expect(statuses(report)["Tailscale HTTPS"] == .ok)
        #expect(report.nextStep == .pair)
    }

    @Test func httpsConfigWhoseServerDoesNotAnswerIsNotPairable() throws {
        let report = try SSHPreflightProbe.parse(
            Self.output(oppi: "/opt/homebrew/bin/oppi", oppiStatus: Self.oppiStatusLine, oppiAnswers: false)
        )
        #expect(!report.canPairOverSSH)
        #expect(report.nextStep == .install)
        #expect(statuses(report)["Oppi"] == .installs)
        #expect(statuses(report)["Tailscale HTTPS"] == nil)
    }

    @Test func plainHTTPOppiIsNotPairable() throws {
        let http = #"{"ok":true,"data":{"status":{"paired":true,"server":{"port":7749,"transport":"http","tlsMode":"disabled"}}}}"#
        let report = try SSHPreflightProbe.parse(Self.output(oppi: "/opt/homebrew/bin/oppi", oppiStatus: http, oppiAnswers: true))
        #expect(report.nextStep == .install)
    }

    @Test func ownCertificateAndNoTailscaleCLIStillPairOverSSH() throws {
        let selfSigned = #"{"ok":true,"data":{"status":{"paired":true,"server":{"port":7749,"transport":"https","tlsMode":"self-signed"}}}}"#
        let report = try SSHPreflightProbe.parse(
            Self.output(oppi: "/opt/homebrew/bin/oppi", tailscale: "", oppiStatus: selfSigned, oppiAnswers: true)
        )
        #expect(report.nextStep == .pair)
        #expect(statuses(report)["Tailscale HTTPS"] == .info)
        #expect(statuses(report)["Tailscale CLI"] == .info)
    }

    @Test(arguments: [
        "not json", "{\"ok\":true,\"data\":", "[1,2]", "null",
        #"{"paired":true,"server":{"port":7749,"transport":"https","tlsMode":"tailscale"}}"#,
    ])
    func unreadableOppiStatusIsNotFatalAndOffersInstall(json: String) throws {
        let report = try SSHPreflightProbe.parse(Self.output(oppi: "/opt/homebrew/bin/oppi", oppiStatus: json, oppiAnswers: true))
        #expect(report.oppiStatus == nil)
        #expect(statuses(report)["Oppi"] == .installs)
        #expect(report.nextStep == .install)
    }

    @Test func statusWithoutEndMarkerIsNotTrusted() {
        #expect(throws: SSHPreflightFailure.probeIncomplete) {
            try SSHPreflightProbe.parse(
                Self.output(oppi: "/opt/homebrew/bin/oppi", oppiStatus: Self.oppiStatusLine, end: false)
            )
        }
    }

    @Test func loginShellNoiseAndCRLFAreIgnored() throws {
        let noisy = "Last login: Mon\r\nwelcome=to zsh\r\n" + Self.output().replacingOccurrences(of: "\n", with: "\r\n")
        let report = try SSHPreflightProbe.parse(noisy)
        #expect(report.user == "alex")
        #expect(report.nodeVersion == "v22.19.0")
    }

    @Test func outputWithoutEndMarkerIsNotTrusted() {
        #expect(throws: SSHPreflightFailure.probeIncomplete) {
            try SSHPreflightProbe.parse(Self.output(end: false))
        }
        #expect(throws: SSHPreflightFailure.probeIncomplete) {
            try SSHPreflightProbe.parse("")
        }
    }

    @Test func linuxHostIsSupportedAndDoesNotNeedCommandLineTools() throws {
        let linux = """
        user=alex
        kernel=Linux
        release=6.8.0
        arch=x86_64
        macos=
        os=Ubuntu 24.04.1 LTS
        node=/usr/bin/node
        git=/usr/bin/git
        oppi=
        tailscale=/usr/bin/tailscale
        node_version=v22.20.0
        clt=0
        end=1
        """
        let report = try SSHPreflightProbe.parse(linux)
        #expect(report.isLinux)
        #expect(report.isSupportedHost)
        #expect(!report.isMacOS)
        #expect(report.osRelease == "Ubuntu 24.04.1 LTS")
        let quoted = try SSHPreflightProbe.parse(linux.replacingOccurrences(of: "os=Ubuntu 24.04.1 LTS", with: "os=\"Ubuntu 24.04.1 LTS\""))
        #expect(quoted.osRelease == "Ubuntu 24.04.1 LTS")
        #expect(statuses(report)["System"] == .ok)
        #expect(report.checks.first { $0.title == "System" }?.detail == "Ubuntu 24.04.1 LTS (x86_64)")
        // `/usr/bin/git` is real git on Linux. The Command Line Tools rule is macOS-only.
        #expect(statuses(report)["git"] == .ok)
    }

    @Test func linuxWithoutOsReleaseStillCounts() throws {
        let report = try SSHPreflightProbe.parse("""
        user=alex
        kernel=Linux
        release=6.8.0-alpine
        arch=aarch64
        macos=
        os=
        node=
        git=
        oppi=
        tailscale=
        node_version=
        clt=0
        end=1
        """)
        #expect(report.osRelease == nil)
        #expect(report.checks.first { $0.title == "System" }?.detail == "Linux 6.8.0-alpine (aarch64)")
        #expect(statuses(report)["System"] == .ok)
        #expect(report.nextStep == .install)
    }

    @Test func linuxServingTailscaleHTTPSIsReadyToPair() throws {
        let report = try SSHPreflightProbe.parse("""
        user=alex
        kernel=Linux
        release=6.8.0
        arch=x86_64
        os=Debian GNU/Linux 12 (bookworm)
        node=/usr/bin/node
        node_version=v22.19.0
        git=/usr/bin/git
        oppi=/usr/local/bin/oppi
        tailscale=/usr/bin/tailscale
        clt=0
        oppi_status=\(Self.oppiStatusLine)
        oppi_health=1
        end=1
        """)
        #expect(report.nextStep == .pair)
    }

    @Test(arguments: ["Windows_NT", "FreeBSD"])
    func otherKernelsAreUnsupported(kernel: String) throws {
        let report = try SSHPreflightProbe.parse("""
        user=alex
        kernel=\(kernel)
        release=10.0
        arch=x86_64
        macos=
        os=
        node=/usr/bin/node
        git=/usr/bin/git
        oppi=
        tailscale=
        node_version=v22.20.0
        clt=0
        end=1
        """)
        #expect(!report.isSupportedHost)
        #expect(report.nextStep == .unsupported)
        #expect(statuses(report)["System"] == .missing)
        // Install & Start is not offered, so nothing claims it would add Oppi.
        #expect(!report.checks.contains { $0.status == .installs })
        #expect(report.checks.first { $0.title == "System" }?.detail.contains("supports macOS and Linux") == true)
    }
}

@Suite("SSH pair invite mint")
struct SSHPairMintTests {
    private static let httpsStatus = #"{"ok":true,"data":{"status":{"paired":true,"server":{"port":7749,"transport":"https","tlsMode":"self-signed"}}}}"#
    private static let httpStatus = #"{"ok":true,"data":{"status":{"paired":true,"server":{"port":7749,"transport":"http","tlsMode":"disabled"}}}}"#

    private static func statusOutput(_ json: String, end: Bool = true) -> String {
        "oppi_status=\(json)\n" + (end ? "end=1\n" : "")
    }

    private static let inviteJSON = """
    {"name":"studio","pairingToken":"pt","fingerprint":"sha256:abc","host":"studio.local","port":7749,"scheme":"https","inviteURL":"oppi://connect?host=studio.local"}
    """

    @Test func httpsStatusAllowsMintAndHTTPDoesNot() {
        #expect(SSHPairMint.servesHTTPS(Self.statusOutput(Self.httpsStatus)))
        #expect(!SSHPairMint.servesHTTPS(Self.statusOutput(Self.httpStatus)))
        #expect(!SSHPairMint.servesHTTPS(Self.statusOutput(Self.httpsStatus, end: false)))
        #expect(!SSHPairMint.servesHTTPS("oppi_status=not json\nend=1\n"))
    }

    @Test func selfSignedHTTPSCanPairWithoutTailscale() throws {
        let report = try SSHPreflightProbe.parse("""
        user=alex
        kernel=Darwin
        release=25.1.0
        arch=arm64
        macos=26.1
        node=/opt/homebrew/bin/node
        node_version=v22.19.0
        git=/usr/bin/git
        oppi=/usr/local/bin/oppi
        tailscale=
        clt=1
        oppi_status=\(Self.httpsStatus)
        oppi_health=1
        end=1
        """)
        #expect(report.canPairOverSSH)
    }

    @Test func pairScriptIsFixedAndDoesNotTakeSecrets() {
        #expect(SSHPairMint.pairScript.contains("exec oppi pair --json"))
        #expect(!SSHPairMint.pairScript.contains("--ttl"))
        #expect(!SSHPairMint.pairScript.contains("--show-token"))
        #expect(!SSHPairMint.pairScript.contains("--host"))
        #expect(!SSHPairMint.statusScript.contains("oppi pair"))
        #expect(SSHPairMint.statusScript.contains("https://127.0.0.1:${port}/health"))
        #expect(SSHPairMint.statusScript.contains("curl -sk --max-time 5"))
        #expect(SSHPairMint.statusScript.contains("NODE_TLS_REJECT_UNAUTHORIZED=0"))
    }

    @Test func wgetHealthFallbackCannotLeaveLoopbackOrPersistHSTS() throws {
        let invocations = SSHPairMint.statusScript.split(separator: "\n")
            .filter { $0.contains("body=$(wget ") }
        #expect(invocations.count == 1)
        let invocation = try #require(invocations.first)
        // Redirects and proxies must not supply another host's health body;
        // the read-only preflight must not update ~/.wget-hsts either.
        #expect(invocation.trimmingCharacters(in: .whitespaces) ==
            #"body=$(wget -qO- --max-redirect=0 --no-proxy --no-hsts --no-check-certificate --timeout=5 "https://127.0.0.1:${port}/health" || true)"#)
    }

    @Test func tailnetNamesUseTheNodeAndOnlyTheSetupCheckFailsClosedWhenItStops() {
        for stopped in [SSHDial.WhenNodeStopped.fail, .direct] {
            #expect(SSHDial.route(host: "studio.local", tailnetRunning: false, whenNodeStopped: stopped) == .direct)
            #expect(SSHDial.route(host: "oppi.example.com", tailnetRunning: true, whenNodeStopped: stopped) == .direct)
            for name in ["studio.tail1234.ts.net", "studio.tail1234.ts.net.", "studio.example.beta.tailscale.net"] {
                #expect(SSHDial.route(host: name, tailnetRunning: true, whenNodeStopped: stopped) == .tailnet)
            }
        }
        #expect(SSHDial.route(host: "studio.tail1234.ts.net", tailnetRunning: false, whenNodeStopped: .fail) == .tailnetRequired)
        #expect(SSHDial.route(host: "studio.tail1234.ts.net", tailnetRunning: false, whenNodeStopped: .direct) == .direct)
    }

    /// A Headscale name under the learned MagicDNS suffix dials like a Tailscale name.
    @Test func learnedTailnetNamesUseTheNode() {
        let headscale = TailnetHostMatch(learnedSuffix: "oppi.test")
        func route(_ host: String, running: Bool, _ stopped: SSHDial.WhenNodeStopped, _ match: TailnetHostMatch) -> SSHDial.Route {
            SSHDial.route(host: host, tailnetRunning: running, whenNodeStopped: stopped, inAppTailnet: true, hostMatch: match)
        }
        #expect(route("mac.oppi.test", running: true, .fail, headscale) == .tailnet)
        #expect(route("mac.oppi.test", running: false, .fail, headscale) == .tailnetRequired)
        #expect(route("mac.oppi.test", running: false, .direct, headscale) == .direct)
        #expect(route("mac.evil-oppi.test", running: true, .fail, headscale) == .direct)
        #expect(route("mac.oppi.test", running: true, .fail, .tailscale) == .direct)
    }

    /// The Mac has no node of its own; the Tailscale app routes the name, so
    /// even Set Up a Computer dials it directly instead of asking for a node.
    @Test func withoutAnInAppNodeTailnetNamesDialDirectly() {
        for stopped in [SSHDial.WhenNodeStopped.fail, .direct] {
            #expect(SSHDial.route(
                host: "studio.tail1234.ts.net", tailnetRunning: false, whenNodeStopped: stopped, inAppTailnet: false
            ) == .direct)
        }
    }

    @Test func inviteJSONDecodesAndRejectsUnsafeOutput() throws {
        let invite = try SSHPairMint.invite(from: "\n" + Self.inviteJSON + "\n")
        #expect(invite.inviteURL == "oppi://connect?host=studio.local")
        #expect(invite.scheme == "https")
        #expect(throws: SSHPreflightFailure.inviteInvalid) {
            try SSHPairMint.invite(from: Self.inviteJSON.replacingOccurrences(of: "https", with: "http"))
        }
        #expect(throws: SSHPreflightFailure.inviteInvalid) {
            try SSHPairMint.invite(from: "notice\n" + Self.inviteJSON)
        }
        #expect(throws: SSHPreflightFailure.inviteInvalid) {
            try SSHPairMint.invite(from: "")
        }
        let evil = Self.inviteJSON.replacingOccurrences(
            of: "oppi://connect?host=studio.local",
            with: "oppi://evil"
        )
        let web = Self.inviteJSON.replacingOccurrences(
            of: "oppi://connect?host=studio.local",
            with: "https://connect"
        )
        #expect(throws: SSHPreflightFailure.inviteInvalid) {
            try SSHPairMint.invite(from: evil)
        }
        #expect(throws: SSHPreflightFailure.inviteInvalid) {
            try SSHPairMint.invite(from: web)
        }
    }
}

@Suite("SSH health protocol check")
struct SSHHealthProtocolCheckTests {
    /// Runs the probe's own health check under `/bin/sh`, as the computer does,
    /// with a stand-in `curl` on PATH answering `body`. No network is involved.
    private func reportsOppiAnswers(_ body: String) throws -> Bool {
        let home = FileManager.default.temporaryDirectory.appending(path: "ssh-health-\(UUID().uuidString)")
        let tools = home.appending(path: "bin")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let curl = tools.appending(path: "curl")
        try Data("#!/bin/sh\nprintf '%s' \"$OPPI_TEST_BODY\"\n".utf8).write(to: curl)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)

        let output = try runShell(
            "status=$OPPI_TEST_STATUS\n" + SSHPreflightProbe.healthCheck + "\nprintf '%s\\n' \"$healthy\"",
            environment: [
                "HOME": home.path,
                "PATH": "\(tools.path):/usr/bin:/bin",
                "OPPI_TEST_STATUS": #"{"data":{"status":{"paired":true,"server":{"port":7749,"transport":"https","tlsMode":"self-signed"}}}}"#,
                "OPPI_TEST_BODY": body,
            ]
        )
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Runs `script` under `/bin/sh` with only `environment` and returns stdout.
    private func runShell(_ script: String, environment: [String: String]) throws -> String {
        let output = FileManager.default.temporaryDirectory.appending(path: "shell-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 1, output.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        let argv = ["/bin/sh", "-c", script]
        let env = environment.map { "\($0.key)=\($0.value)" }
        var cArgs = argv.map { strdup($0) } + [nil]
        var cEnv = env.map { strdup($0) } + [nil]
        defer { (cArgs + cEnv).forEach { free($0) } }
        var pid: pid_t = 0
        try #require(posix_spawn(&pid, "/bin/sh", &actions, nil, &cArgs, &cEnv) == 0)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        try #require((status >> 8) & 0xFF == 0)
        return try String(contentsOf: output, encoding: .utf8)
    }

    @Test(arguments: [
        (#"{"ok":true,"protocol":1}"#, false),
        (#"{"ok":true,"protocol":2}"#, true),
        (#"{"ok":true,"protocol":3}"#, true),
        (#"{"ok":true}"#, false),
        (#"{"ok":false,"protocol":2}"#, false),
        ("<html>Another service</html>", false),
    ])
    func theHealthCheckAcceptsTheMinimumProtocolOrANewerOne(body: String, answers: Bool) throws {
        let reported = try reportsOppiAnswers(body)
        #expect(reported == answers)
    }
}
