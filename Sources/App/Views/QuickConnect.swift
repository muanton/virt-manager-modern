import AppKit

/// Small conveniences built on top of an established port forward: copy the
/// local address, open it in a browser, or SSH to the guest (via ProxyJump
/// through the libvirt host, so the guest needs no managed tunnel).
enum QuickConnect {
    static func copyLocalAddress(localPort: Int) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("localhost:\(localPort)", forType: .string)
    }

    static func openInBrowser(localPort: Int) {
        guard let url = URL(string: "http://127.0.0.1:\(localPort)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// `ssh -J [user@]host[:port] guestUser@guestIP` — the jump host is the
    /// libvirt server, which can route to the (often private) guest IP.
    static func sshArguments(sshHost: String, sshUser: String?, sshPort: Int?,
                             guestUser: String, guestIP: String) -> [String] {
        var jump = ""
        if let sshUser, !sshUser.isEmpty { jump += "\(sshUser)@" }
        jump += sshHost
        if let sshPort { jump += ":\(sshPort)" }
        return ["ssh", "-J", jump, "\(guestUser)@\(guestIP)"]
    }

    static func sshCommand(sshHost: String, sshUser: String?, sshPort: Int?,
                           guestUser: String, guestIP: String) -> String {
        shellJoin(sshArguments(sshHost: sshHost, sshUser: sshUser, sshPort: sshPort,
                               guestUser: guestUser, guestIP: guestIP))
    }

    static func openSSH(sshHost: String, sshUser: String?, sshPort: Int?,
                        guestUser: String, guestIP: String) {
        runInTerminal(sshCommand(sshHost: sshHost, sshUser: sshUser, sshPort: sshPort,
                                 guestUser: guestUser, guestIP: guestIP))
    }

    /// Opens an interactive SSH session to the libvirt host itself. Used to
    /// fix a failed connection: accept an unknown host key or unlock a key
    /// once, after which libvirt's non-interactive `ssh` succeeds.
    static func openHostSSH(host: String, user: String?, port: Int?) {
        var args = ["ssh"]
        if let port { args += ["-p", String(port)] }
        args.append(user.map { "\($0)@\(host)" } ?? host)
        args.append("echo; echo \"Connected to $(hostname). Close this window and click Retry.\"")
        runInTerminal(shellJoin(args))
    }

    /// Runs `command` in a new window of the user's terminal app. Writes a
    /// self-deleting `.command` file and opens it: unlike scripting Terminal
    /// over Apple Events, this needs no Automation permission and keeps
    /// working in a hardened-runtime (notarized) build.
    static func runInTerminal(_ command: String) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VirtManagerModern", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("ssh-\(UUID().uuidString.prefix(8)).command")
        let script = "#!/bin/zsh\nrm -f -- \"$0\"\nclear\n\(command)\n"
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// POSIX single-quote escaping, so user-entered names can't break the line.
    static func shellQuote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "@%_+=:,./-".contains($0)) }) {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func shellJoin(_ args: [String]) -> String {
        args.map(shellQuote).joined(separator: " ")
    }
}
