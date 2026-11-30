import Foundation

/// 把工具调用翻成人话：语义图标 + 简洁名称 + 一句话核心摘要
enum ToolDescribe {
    static func icon(_ name: String) -> String {
        switch name {
        case "run_command": return "terminal"
        case "read_file": return "doc.text"
        case "write_file": return "doc.badge.plus"
        case "edit_file", "search_replace", "str_replace": return "pencil.line"
        case "list_dir", "list_directory": return "folder"
        case "grep", "search", "codebase_search": return "magnifyingglass"
        case "web_search", "search_web": return "globe"
        case "browse", "web_fetch", "fetch": return "safari"
        case "delete_file": return "trash"
        case "update_steps": return "checklist"
        case "manage_task": return "clock.arrow.circlepath"
        case "invoke_subagent", "define_subagent", "manage_subagents", "swarm": return "sparkles"
        case "run_workflow": return "flowchart"
        case "schedule": return "calendar.badge.clock"
        case "ask_question": return "questionmark.bubble"
        case "send_message": return "paperplane"
        default:
            if name.hasPrefix("mcp__") || name.hasPrefix("mcp_") {
                return "point.3.connected.trianglepath.dotted"
            }
            return "wrench.and.screwdriver"
        }
    }

    static func title(_ name: String) -> String {
        switch name {
        case "run_command": return "执行命令"
        case "read_file": return "读取文件"
        case "write_file": return "写入文件"
        case "edit_file", "search_replace", "str_replace": return "编辑文件"
        case "list_dir", "list_directory": return "列出目录"
        case "grep", "search", "codebase_search": return "搜索代码"
        case "web_search", "search_web": return "联网搜索"
        case "browse", "web_fetch", "fetch": return "打开网页"
        case "delete_file": return "删除文件"
        case "update_steps": return "更新进度"
        case "invoke_subagent": return "启动子代理"
        case "define_subagent": return "定义子代理"
        case "manage_subagents": return "管理子代理"
        case "swarm": return "多代理协作"
        case "run_workflow": return "运行工作流"
        case "schedule": return "定时调度"
        case "manage_task": return "后台任务"
        case "ask_question": return "发起确认"
        case "send_message": return "发送消息"
        default:
            if name.hasPrefix("mcp__") {
                let parts = name.dropFirst(5).components(separatedBy: "__")
                if parts.count >= 2 {
                    return "MCP · \(parts[0]) · \(parts.dropFirst().joined(separator: "/"))"
                }
            } else if name.hasPrefix("mcp_") {
                let rest = String(name.dropFirst(4)).replacingOccurrences(of: "_", with: " ")
                return "MCP · \(rest)"
            }
            return name.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func detail(name: String, input: String) -> String {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }

        let fields = jsonFields(raw)
        let text = fields["toolSummary"] ?? fields["CommandLine"] ?? fields["command"] ?? fields["cmd"] ?? raw
        let path = fields["Path"] ?? fields["path"] ?? fields["file_path"] ?? fields["target_file"]

        switch name {
        case "update_steps":
            return summarizeSteps(raw)
        case "manage_task":
            let action = fields["Action"] ?? ""
            switch action.lowercased() {
            case "status": return "查询运行状态"
            case "kill": return "终止后台任务"
            case "list": return "查看任务列表"
            case "send_input": return "发送输入"
            default: return clip(action.isEmpty ? "查看任务" : action, 36)
            }
        case "run_command":
            if let summary = fields["toolSummary"], !summary.isEmpty {
                return clip(summary, 52)
            }
            return commandDetail(fields["CommandLine"] ?? fields["command"] ?? fields["cmd"] ?? raw)
        case "read_file":
            return shortPath(path ?? text)
        case "write_file":
            return shortPath(path ?? text)
        case "edit_file", "search_replace", "str_replace":
            return shortPath(path ?? text)
        case "list_dir", "list_directory":
            return shortPath(path ?? text)
        case "grep", "search", "codebase_search":
            let q = fields["pattern"] ?? fields["query"] ?? text
            return "「" + clip(q, 38) + "」"
        case "web_search", "search_web":
            return "「" + clip(fields["query"] ?? text, 38) + "」"
        case "browse", "web_fetch", "fetch":
            return clip(fields["url"] ?? text, 46)
        case "invoke_subagent":
            return clip(fields["Role"] ?? fields["TypeName"] ?? text, 40)
        case "run_workflow":
            return clip(fields["Description"] ?? text, 46)
        case "schedule":
            return clip(fields["CronExpression"] ?? fields["Prompt"] ?? text, 46)
        default:
            return clip(text, 54)
        }
    }

    private static func summarizeSteps(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let steps = obj["steps"] as? [[String: Any]], !steps.isEmpty else {
            return "同步任务清单"
        }
        let doneCount = steps.filter { ($0["status"] as? String) == "done" }.count
        if let active = steps.first(where: { ($0["status"] as? String) == "in_progress" }),
           let title = active["title"] as? String, !title.isEmpty {
            return "\(clip(title, 28)) (\(doneCount)/\(steps.count))"
        }
        if doneCount == steps.count {
            return "全部完成 (\(doneCount)/\(steps.count))"
        }
        return "已完成 \(doneCount)/\(steps.count) 步"
    }

    private static func commandDetail(_ cmd: String) -> String {
        let line = cmd.components(separatedBy: .newlines).first ?? cmd
        let parts = line.split(separator: " ").map(String.init)
        guard let bin = parts.first else { return clip(cmd, 54) }
        let args = Array(parts.dropFirst())

        switch bin {
        case "ls":
            return "列出 " + shortPath(args.last(where: { !$0.hasPrefix("-") }) ?? ".")
        case "cd":
            return "进入 " + shortPath(args.first ?? "")
        case "pwd":
            return "查看当前目录"
        case "cat", "head", "tail", "less", "more":
            return "查看 " + shortPath(args.last(where: { !$0.hasPrefix("-") }) ?? "")
        case "mkdir":
            return "新建目录 " + shortPath(args.last(where: { !$0.hasPrefix("-") }) ?? "")
        case "rm":
            return "删除 " + shortPath(args.last(where: { !$0.hasPrefix("-") }) ?? "")
        case "cp":
            return "复制 " + shortPath(args.last(where: { !$0.hasPrefix("-") }) ?? "")
        case "mv":
            return "移动 " + shortPath(args.last(where: { !$0.hasPrefix("-") }) ?? "")
        case "grep", "rg":
            let q = args.first(where: { !$0.hasPrefix("-") }) ?? ""
            return "搜索「" + clip(q, 28) + "」"
        case "find":
            return "查找 " + shortPath(args.first(where: { !$0.hasPrefix("-") }) ?? "")
        case "python3", "python", "pip", "pip3":
            return clip(line, 54)
        case "git":
            return "git " + clip(args.joined(separator: " "), 46)
        case "curl", "wget":
            return "请求 " + clip(args.last(where: { $0.hasPrefix("http") }) ?? "", 40)
        default:
            return clip(line, 54)
        }
    }

    private static func shortPath(_ p: String) -> String {
        let s = p.trimmingCharacters(in: .whitespaces)
        guard s.count > 28 else { return s }
        let parts = s.split(separator: "/").map(String.init)
        if parts.count >= 2 { return "…/" + parts.suffix(2).joined(separator: "/") }
        return "…" + String(s.suffix(24))
    }

    private static func clip(_ s: String, _ n: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }

    private static func jsonFields(_ s: String) -> [String: String] {
        guard s.hasPrefix("{"), let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var out: [String: String] = [:]
        for (k, v) in obj {
            if let str = v as? String { out[k] = str }
        }
        return out
    }
}
