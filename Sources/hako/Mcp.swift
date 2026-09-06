import ArgumentParser
import Containerization
import Foundation

/// Model Context Protocol server over stdio. One tool, `hako_run`, plus commit
/// listing. Register with:  claude mcp add hako -- hako mcp
struct Mcp: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve HakoVM as an MCP tool server on stdio")
    @Option(name: .long, help: "Default image for hako_run") var image: String = "docker.io/library/alpine:3.20"
    @Option(name: .long, help: "Default mount host:guest, repeatable") var mount: [String] = []
    @Flag(name: .long, help: "Allow tools to request --network") var allowNetwork = false
    @Flag(name: .long, help: "Allow tools to mount arbitrary host paths") var allowMounts = false

    nonisolated(unsafe) static let tools: [[String: Any]] = [
        [
            "name": "hako_run",
            "description": "Run a shell command in a fresh, disposable Linux microVM (hardware isolated, no network unless requested). Returns stdout, stderr and exit code. Use `from` to boot a commit that already has dependencies installed, and `commit` to save the rootfs after a successful install step.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "command": ["type": "string", "description": "Shell command, run with /bin/sh -c"],
                    "image": ["type": "string", "description": "OCI image, e.g. python:3.12-alpine"],
                    "from": ["type": "string", "description": "Boot from a named commit instead of an image"],
                    "commit": ["type": "string", "description": "Save the rootfs under this name if the command exits 0"],
                    "cwd": ["type": "string", "description": "Working directory in the guest", "default": "/work"],
                    "mounts": ["type": "array", "items": ["type": "string"], "description": "host:guest directory shares"],
                    "network": ["type": "boolean", "description": "Give the VM a NAT interface (for installs)"],
                    "timeout": ["type": "integer", "description": "Seconds before the command is killed", "default": 120],
                    "memory": ["type": "integer", "description": "MiB", "default": 1024],
                ],
                "required": ["command"],
            ],
        ],
        [
            "name": "hako_commits",
            "description": "List saved rootfs commits available to hako_run's `from`.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
    ]

    func run() async throws {
        let stdin = FileHandle.standardInput
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let data = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = msg["id"]
            let method = msg["method"] as? String ?? ""
            let params = msg["params"] as? [String: Any] ?? [:]
            var result: Any? = nil
            var error: [String: Any]? = nil
            switch method {
            case "initialize":
                result = ["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                          "capabilities": ["tools": [:]],
                          "serverInfo": ["name": "hako", "version": "0.3.0"]]
            case "notifications/initialized", "notifications/cancelled": continue
            case "ping": result = [:]
            case "tools/list": result = ["tools": Self.tools]
            case "tools/call":
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                do { result = try await call(name, args) }
                catch { result = ["content": [["type": "text", "text": "error: \(error)"]], "isError": true] }
            default:
                error = ["code": -32601, "message": "method not found: \(method)"]
            }
            guard id != nil else { continue }
            var resp: [String: Any] = ["jsonrpc": "2.0", "id": id!]
            if let error { resp["error"] = error } else { resp["result"] = result ?? [:] }
            let out = try JSONSerialization.data(withJSONObject: resp)
            FileHandle.standardOutput.write(out); FileHandle.standardOutput.write("\n".data(using: .utf8)!)
        }
        _ = stdin
    }

    func call(_ name: String, _ a: [String: Any]) async throws -> [String: Any] {
        switch name {
        case "hako_commits":
            let fm = FileManager.default
            let names = ((try? fm.contentsOfDirectory(atPath: Env.commitsDir.path)) ?? [])
                .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
            return ["content": [["type": "text", "text": names.isEmpty ? "(no commits)" : names.joined(separator: "\n")]]]
        case "hako_run":
            guard let command = a["command"] as? String else { throw ValidationError("command required") }
            var opts = try CommonOptions.parse([])
            opts.image = a["image"] as? String ?? image
            opts.from = a["from"] as? String
            opts.memory = UInt64(a["memory"] as? Int ?? 1024)
            opts.lean = true
            let wantNet = a["network"] as? Bool ?? false
            if wantNet && !allowNetwork { throw ValidationError("network requested but server started without --allow-network") }
            opts.network = wantNet
            var mounts = mount
            if let extra = a["mounts"] as? [String], !extra.isEmpty {
                guard allowMounts else { throw ValidationError("mounts requested but server started without --allow-mounts") }
                mounts += extra
            }
            opts.mount = mounts
            let cwd = a["cwd"] as? String ?? (mounts.first.map { String($0.split(separator: ":").last ?? "/") } ?? "/")
            let r = try await Sandbox.run(opts: opts, cwd: cwd, command: ["/bin/sh", "-c", command],
                                          timeout: a["timeout"] as? Int ?? 120, commit: a["commit"] as? String, stream: false)
            var text = r.stdout
            if !r.stderr.isEmpty { text += (text.isEmpty ? "" : "\n") + "[stderr]\n" + r.stderr }
            text += "\n[exit \(r.exit)\(r.timedOut ? ", timed out" : "")\(r.committed.map { ", committed \($0)" } ?? "")]"
            return ["content": [["type": "text", "text": text]], "isError": r.exit != 0]
        default: throw ValidationError("unknown tool \(name)")
        }
    }
}
