import AppKit
import SwiftUI
import SSHMonCore

extension PanelView {
    var containerSection: some View {
        module {
            HStack(spacing: 7) {
                Button { containersExpanded.toggle() } label: { sectionTitle("容器", expanded: containersExpanded) }
                    .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .semibold))
                let items = model.snapshot?.containers ?? []
                Text(demo ? "18 运行 · 2 停止" : items.isEmpty ? "" : "\(items.filter { $0.state == "running" }.count) 运行 · \(items.filter { $0.state != "running" }.count) 停止")
                    .font(.system(size: 9.5)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button { containersExpanded = true; searchFocus = .containers } label: { Image(systemName: "magnifyingglass").frame(width: 20, height: 20) }
                    .buttonStyle(MonitorControlStyle()).accessibilityLabel("搜索容器")
            }
            if containersExpanded {
                TextField("搜索容器", text: $containerQuery).textFieldStyle(.roundedBorder).font(.system(size: 10))
                    .focused($searchFocus, equals: .containers).onAppear { searchFocus = .containers }
                    .onExitCommand { if containerQuery.isEmpty { containersExpanded = false } else { containerQuery = "" } }
                HStack {
                    Picker("容器排序", selection: $containerSort) { ForEach(ResourceSort.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden().pickerStyle(.segmented)
                    Toggle("仅运行", isOn: $runningOnly).toggleStyle(.checkbox).font(.system(size: 10))
                }
            }
            VStack(spacing: 0) {
                if demo {
                    ForEach(Array(sampleContainers.prefix(containersExpanded ? 100 : 3))) { item in
                        resourceRow(item.name, percent: MetricFormat.percent(item.cpu), memory: MetricFormat.bytes(item.memory), running: item.running)
                            .contextMenu { containerContextMenu(name: item.name, running: item.running) }
                    }
                    if sampleContainers.isEmpty { emptyNote("没有匹配的容器").padding(.vertical, 6) }
                } else {
                    ForEach(Array(filteredContainers.prefix(containersExpanded ? 100 : 3))) { item in
                        resourceRow(cleanLabel(item.name), percent: MetricFormat.percent(item.cpuPercent), memory: MetricFormat.bytes(item.memoryBytes), running: item.state == "running")
                            .help("\(cleanLabel(item.status))（右键可快速查看日志或进入容器终端）")
                            .contextMenu { containerContextMenu(name: item.name, running: item.state == "running") }
                    }
                    if filteredContainers.isEmpty { emptyNote(model.moduleDescription("containers")).padding(.vertical, 6) }
                }
            }
            if !demo, containersExpanded && filteredContainers.count > 100 { emptyNote("显示资源占用最高的 100 项，可通过搜索定位") }
            if model.snapshot?.containers.isEmpty == false { moduleNote("containers") }
        }
    }

    var sampleContainers: [PanelSampleResource] {
        let samples = [PanelSampleResource(name: "api-server", cpu: 6.8, memory: 680 * 1_048_576),
                       PanelSampleResource(name: "postgres", cpu: 12.4, memory: 2_254_857_830),
                       PanelSampleResource(name: "redis", cpu: 1.6, memory: 128 * 1_048_576),
                       PanelSampleResource(name: "nginx", cpu: 0.4, memory: 42 * 1_048_576, running: false)]
        return samples.filter { (!runningOnly || $0.running) && (containerQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(containerQuery)) }
            .sorted { containerSort == .cpu ? $0.cpu > $1.cpu : $0.memory > $1.memory }
    }

    var filteredContainers: [LinuxContainerUsage] {
        (model.snapshot?.containers ?? []).filter { (!runningOnly || $0.state == "running") && (containerQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(containerQuery)) }
            .sorted { first, second in
                let a = containerSort == .cpu ? first.cpuPercent ?? -1 : first.memoryBytes.map(Double.init) ?? -1
                let b = containerSort == .cpu ? second.cpuPercent ?? -1 : second.memoryBytes.map(Double.init) ?? -1
                return a == b ? first.id < second.id : a > b
            }
    }

    var processSection: some View {
        module(showSeparator: false) {
            HStack(spacing: 8) {
                Button { processesExpanded.toggle() } label: { sectionTitle("进程", expanded: processesExpanded) }
                    .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .semibold))
                Menu {
                    ForEach(ResourceSort.allCases, id: \.self) { item in Button(item.rawValue) { processSort = item } }
                } label: { Text(processSort.rawValue).font(.system(size: 10)) }
                    .menuStyle(.borderlessButton).fixedSize().foregroundStyle(MonitorColor.secondary)
                Spacer()
                Button { processesExpanded = true; searchFocus = .processes } label: { Image(systemName: "magnifyingglass").frame(width: 20, height: 20) }
                    .buttonStyle(MonitorControlStyle()).accessibilityLabel("搜索进程")
            }
            if processesExpanded {
                TextField("搜索名称或 PID", text: $processQuery).textFieldStyle(.roundedBorder).font(.system(size: 10))
                    .focused($searchFocus, equals: .processes).onAppear { searchFocus = .processes }
                    .onExitCommand { if processQuery.isEmpty { processesExpanded = false } else { processQuery = "" } }
            }
            VStack(spacing: 0) {
                if demo {
                    ForEach(Array(sampleProcesses.prefix(processesExpanded ? 100 : 3))) { item in
                        resourceRow(item.name, percent: MetricFormat.percent(item.cpu), memory: MetricFormat.bytes(item.memory), running: nil)
                            .contextMenu { processContextMenu(pid: 101, name: item.name) }
                    }
                    if sampleProcesses.isEmpty { emptyNote("没有匹配的进程").padding(.vertical, 6) }
                } else {
                    ForEach(Array(filteredProcesses.prefix(processesExpanded ? 100 : 3))) { process in
                        VStack(alignment: .leading, spacing: 3) {
                            resourceRow(cleanLabel(process.name), percent: MetricFormat.percent(process.cpuPercent), memory: MetricFormat.bytes(process.residentBytes), running: nil)
                            if processesExpanded { Text("PID \(process.pid) · \(cleanLabel(process.state))")
                                .font(.system(size: 9)).foregroundStyle(MonitorColor.secondary).padding(.bottom, 4) }
                        }
                        .help("PID \(process.pid) · \(cleanLabel(process.state))（右键可在终端定位或复制 PID）")
                        .contextMenu { processContextMenu(pid: process.pid, name: process.name) }
                    }
                    if filteredProcesses.isEmpty { emptyNote(model.moduleDescription("processes")).padding(.vertical, 6) }
                }
            }
            if !demo, processesExpanded && filteredProcesses.count > 100 { emptyNote("显示资源占用最高的 100 项，可通过搜索定位") }
            if model.snapshot?.processes.isEmpty == false { moduleNote("processes") }
        }
    }

    var sampleProcesses: [PanelSampleResource] {
        let samples = [PanelSampleResource(name: "postgres", cpu: 12.4, memory: 2_254_857_830),
                       PanelSampleResource(name: "api-server", cpu: 6.8, memory: 680 * 1_048_576),
                       PanelSampleResource(name: "kernel", cpu: 0.9, memory: 48 * 1_048_576)]
        return samples.filter { processQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(processQuery) }
            .sorted { processSort == .cpu ? $0.cpu > $1.cpu : $0.memory > $1.memory }
    }

    var filteredProcesses: [LinuxProcessUsage] {
        (model.snapshot?.processes ?? []).filter { processQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(processQuery) || String($0.pid).contains(processQuery) }
            .sorted { first, second in
                let a = processSort == .cpu ? first.cpuPercent ?? -1 : Double(first.residentBytes)
                let b = processSort == .cpu ? second.cpuPercent ?? -1 : Double(second.residentBytes)
                return a == b ? first.pid < second.pid : a > b
            }
    }

    @ViewBuilder
    func containerContextMenu(name: String, running: Bool) -> some View {
        let trimmed = cleanLabel(name)
        let escaped = SSHShellView.shellEscapePath(trimmed)
        Button {
            dispatchTerminalCommand("docker logs -f --tail 100 \(escaped)", execute: true)
        } label: {
            Label("在终端查看实时日志", systemImage: "doc.text.magnifyingglass")
        }
        if running {
            Button {
                dispatchTerminalCommand("docker exec -it \(escaped) /bin/sh", execute: true)
            } label: {
                Label("进入容器终端 (/bin/sh)", systemImage: "terminal")
            }
        }
        Button {
            dispatchTerminalCommand("docker restart \(escaped)", execute: false)
        } label: {
            Label("预填重启容器命令（不立即回车）", systemImage: "arrow.clockwise")
        }
        Divider()
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(trimmed, forType: .string)
        } label: {
            Label("复制容器名称", systemImage: "doc.on.doc")
        }
    }

    @ViewBuilder
    func processContextMenu(pid: Int, name: String) -> some View {
        let trimmed = cleanLabel(name)
        Button {
            dispatchTerminalCommand("ps -fp \(pid)", execute: true)
        } label: {
            Label("在终端查看进程详情 (PID \(pid))", systemImage: "magnifyingglass")
        }
        Button {
            dispatchTerminalCommand("kill \(pid)", execute: false)
        } label: {
            Label("预填结束进程命令（kill \(pid)，不立即回车）", systemImage: "xmark.octagon")
        }
        Divider()
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("\(pid)", forType: .string)
        } label: {
            Label("复制 PID (\(pid))", systemImage: "number")
        }
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(trimmed, forType: .string)
        } label: {
            Label("复制进程名称", systemImage: "doc.on.doc")
        }
    }

    func dispatchTerminalCommand(_ command: String, execute: Bool) {
        model.runInTerminal?(command, execute)
    }

    func resourceRow(_ name: String, percent: String, memory: String, running: Bool?) -> some View {
        HStack(spacing: 7) {
            if let running { Circle().fill(running ? MonitorColor.mint : MonitorColor.secondary).frame(width: 5, height: 5) }
            Text(name).lineLimit(1).truncationMode(.middle); Spacer(minLength: 3)
            Text(percent).monospacedDigit().frame(width: 49, alignment: .trailing)
            Text(memory).monospacedDigit().frame(width: 65, alignment: .trailing).foregroundStyle(MonitorColor.secondary)
        }.font(.system(size: 11)).frame(height: 23).help(name)
    }
}
