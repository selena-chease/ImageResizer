import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Models

struct LogEntry: Identifiable, Hashable {
    enum Kind: String {
        case info
        case resized
        case skipped
        case failed
    }

    let id = UUID()
    let kind: Kind
    let message: String
    let path: String?
}

struct ScriptEvent: Decodable {
    let event: String
    let total: Int?
    let index: Int?
    let status: String?
    let name: String?
    let path: String?
    let resized: Int?
    let skipped: Int?
    let failed: Int?
    let message: String?
}

// MARK: - ViewModel

@MainActor
final class ResizerViewModel: ObservableObject {
    static let shared = ResizerViewModel()

    @AppStorage("maxSizeText") var maxSizeText: String = ""
    @AppStorage("targetSizeText") var targetSizeText: String = "1376"
    @AppStorage("showSkipped") var showSkipped: Bool = true

    @Published var isProcessing: Bool = false
    @Published var isDropTargeted: Bool = false
    @Published var totalCount: Int = 0
    @Published var processedCount: Int = 0
    @Published var resizedCount: Int = 0
    @Published var skippedCount: Int = 0
    @Published var failedCount: Int = 0
    @Published var currentStatus: String = "Ready"
    @Published var errorBanner: String?
    @Published var logs: [LogEntry] = []

    private var activeProcess: Process?

    var maxSize: Int? {
        guard let value = Int(maxSizeText.trimmingCharacters(in: .whitespaces)), value > 0 else {
            return nil
        }
        return value
    }

    var targetSize: Int? {
        guard let value = Int(targetSizeText.trimmingCharacters(in: .whitespaces)), value > 0 else {
            return nil
        }
        return value
    }

    var isMaxSizeValid: Bool {
        let trimmed = maxSizeText.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || maxSize != nil
    }

    var hasValidSizes: Bool {
        isMaxSizeValid && targetSize != nil
    }

    var filteredLogs: [LogEntry] {
        if showSkipped {
            return logs
        }
        return logs.filter { $0.kind != .skipped }
    }

    var progressFraction: Double {
        guard totalCount > 0 else { return 0 }
        return min(1.0, Double(processedCount) / Double(totalCount))
    }

    func applyPreset(_ size: Int) {
        targetSizeText = String(size)
    }

    func clearLogs() {
        logs.removeAll()
        totalCount = 0
        processedCount = 0
        resizedCount = 0
        skippedCount = 0
        failedCount = 0
        errorBanner = nil
        if !isProcessing {
            currentStatus = "Ready"
        }
    }

    func cancel() {
        guard let proc = activeProcess, proc.isRunning else { return }
        proc.terminate()
        activeProcess = nil
        isProcessing = false
        currentStatus = "Cancelled"
        logs.append(LogEntry(kind: .info, message: "Operation cancelled by user.", path: nil))
    }

    func chooseFilesAndFolders() {
        let panel = NSOpenPanel()
        panel.title = "Choose Images or Folders to Resize"
        panel.prompt = "Resize"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            .jpeg, .png, .webP, .gif, .tiff, .bmp, .folder
        ]
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            processURLs(panel.urls)
        }
    }

    func processURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isProcessing else {
            errorBanner = "A resize job is already running. Wait for it to finish or cancel it first."
            return
        }
        guard isMaxSizeValid, let targetPx = targetSize else {
            errorBanner = "Please enter a valid positive pixel value for Target Size (and Max Size, if set)."
            return
        }
        guard let scriptPath = resolveScriptPath() else {
            errorBanner = "Bundled script 'resize_images.py' could not be found."
            return
        }
        guard let pythonPath = resolveExecutable("python3") else {
            errorBanner = "Python 3 was not found on this Mac."
            return
        }

        errorBanner = nil
        isProcessing = true
        totalCount = 0
        processedCount = 0
        resizedCount = 0
        skippedCount = 0
        failedCount = 0
        currentStatus = "Scanning files…"
        logs.removeAll()

        let filePaths = urls.map { $0.path }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        var scriptArgs = [
            "-u",
            scriptPath,
            "--target-size", String(targetPx),
            "--json"
        ]
        if let maxPx = maxSize {
            scriptArgs.insert(contentsOf: ["--max-size", String(maxPx)], at: 2)
        }
        process.arguments = scriptArgs + filePaths

        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let currentPath = env["PATH"] ?? ""
        let mergedPath = (extraPaths + currentPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) { acc.append(item) }
            }
            .joined(separator: ":")
        env["PATH"] = mergedPath
        env["PYTHONUNBUFFERED"] = "1"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let lineBuffer = LineBuffer()

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let lines = lineBuffer.append(data)
            if !lines.isEmpty {
                Task { @MainActor [weak self] in
                    for line in lines {
                        self?.handleScriptLine(line)
                    }
                }
            }
        }

        let stderrCollector = DataCollector()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty {
                stderrCollector.append(data)
            }
        }

        process.terminationHandler = { [weak self] proc in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil

            let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            var trailingLines = lineBuffer.append(remainingStdout)
            if let finalLine = lineBuffer.flush() {
                trailingLines.append(finalLine)
            }

            let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            if !remainingStderr.isEmpty {
                stderrCollector.append(remainingStderr)
            }
            let stderrText = stderrCollector.string().trimmingCharacters(in: .whitespacesAndNewlines)

            Task { @MainActor [weak self] in
                guard let self else { return }
                for line in trailingLines {
                    self.handleScriptLine(line)
                }
                if self.activeProcess === proc {
                    self.activeProcess = nil
                }
                if self.isProcessing {
                    self.isProcessing = false
                    if proc.terminationStatus != 0 && self.errorBanner == nil {
                        self.errorBanner = stderrText.isEmpty
                            ? "Resize script exited with status \(proc.terminationStatus)."
                            : stderrText
                        self.currentStatus = "Failed"
                    } else if self.totalCount == 0 {
                        self.currentStatus = "No supported images found"
                    } else {
                        self.currentStatus = "Done"
                    }
                }
            }
        }

        do {
            activeProcess = process
            try process.run()
        } catch {
            activeProcess = nil
            isProcessing = false
            errorBanner = "Could not start resize script: \(error.localizedDescription)"
            currentStatus = "Failed"
        }
    }

    private func handleScriptLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard let data = trimmed.data(using: .utf8),
              let event = try? JSONDecoder().decode(ScriptEvent.self, from: data)
        else {
            logs.append(LogEntry(kind: .info, message: trimmed, path: nil))
            return
        }

        switch event.event {
        case "start":
            totalCount = event.total ?? 0
            if totalCount == 0 {
                currentStatus = "No supported images found"
                logs.append(LogEntry(kind: .info, message: "No supported image files were found in the dropped items.", path: nil))
            } else {
                currentStatus = "Processing 0 of \(totalCount)…"
                if let msg = event.message {
                    logs.append(LogEntry(kind: .info, message: msg, path: nil))
                }
            }

        case "item":
            processedCount = event.index ?? (processedCount + 1)
            if let total = event.total {
                totalCount = total
            }
            currentStatus = "Processing \(processedCount) of \(totalCount)…"

            let kind: LogEntry.Kind
            switch event.status {
            case "resized":
                resizedCount += 1
                kind = .resized
            case "skipped":
                skippedCount += 1
                kind = .skipped
            default:
                failedCount += 1
                kind = .failed
            }
            if let msg = event.message {
                logs.append(LogEntry(kind: kind, message: msg, path: event.path))
            }

        case "summary":
            if let r = event.resized { resizedCount = r }
            if let s = event.skipped { skippedCount = s }
            if let f = event.failed { failedCount = f }
            if let t = event.total { totalCount = t }
            processedCount = totalCount
            currentStatus = "Done"
            if let msg = event.message {
                logs.append(LogEntry(kind: .info, message: msg, path: nil))
            }

        case "error":
            let msg = event.message ?? "Unknown error"
            errorBanner = msg
            currentStatus = "Error"
            logs.append(LogEntry(kind: .failed, message: msg, path: nil))

        default:
            if let msg = event.message {
                logs.append(LogEntry(kind: .info, message: msg, path: nil))
            }
        }
    }

    private func resolveScriptPath() -> String? {
        if let bundled = Bundle.main.url(forResource: "resize_images", withExtension: "py") {
            return bundled.path
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let fallback = execDir.appendingPathComponent("../Resources/resize_images.py").standardizedFileURL.path
        if FileManager.default.fileExists(atPath: fallback) {
            return fallback
        }
        return nil
    }

    private func resolveExecutable(_ name: String) -> String? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            "/bin/\(name)"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}

// MARK: - Thread-safe stream helpers

private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)

        var lines: [String] = []
        let newline = UInt8(ascii: "\n")
        while let idx = buffer.firstIndex(of: newline) {
            let lineData = buffer[..<idx]
            if let str = String(data: lineData, encoding: .utf8) {
                lines.append(str)
            }
            buffer.removeSubrange(...idx)
        }
        return lines
    }

    func flush() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return nil }
        let str = String(data: buffer, encoding: .utf8)
        buffer.removeAll()
        return str
    }
}

private final class DataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
    }

    func string() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - App Delegate (supports dropping files onto the .app icon in Finder/Dock)

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            ResizerViewModel.shared.processURLs(urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - Views

struct ContentView: View {
    @ObservedObject var vm: ResizerViewModel

    private let presets = [1024, 1376, 1920, 2560, 3840, 5120, 5504]

    var body: some View {
        VStack(spacing: 16) {
            headerSection
            settingsSection

            if let errorBanner = vm.errorBanner {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorBanner)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        vm.errorBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                }
                .padding(10)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.red.opacity(0.35), lineWidth: 1)
                )
            }

            dropZoneSection

            if vm.isProcessing || !vm.logs.isEmpty {
                resultsSection
            }
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 520)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Image Resizer")
                    .font(.title2.weight(.semibold))
                Text("Resize images larger than Max Size down to Target Size in-place.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                ForEach(presets, id: \.self) { size in
                    Button("\(size) px") {
                        vm.applyPreset(size)
                    }
                }
            } label: {
                Label("Presets", systemImage: "slider.horizontal.3")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var settingsSection: some View {
        HStack(spacing: 14) {
            sizeInputCard(
                title: "Max Size",
                subtitle: "Optional · resize if W or H exceeds",
                placeholder: "Optional",
                text: $vm.maxSizeText,
                isValid: vm.isMaxSizeValid
            )
            sizeInputCard(
                title: "Target Size",
                subtitle: "Fit within bounding box",
                placeholder: "1376",
                text: $vm.targetSizeText,
                isValid: vm.targetSize != nil
            )
        }
        .disabled(vm.isProcessing)
    }

    private func sizeInputCard(
        title: String,
        subtitle: String,
        placeholder: String,
        text: Binding<String>,
        isValid: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField(placeholder, text: text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onChange(of: text.wrappedValue) { _, newValue in
                        let digitsOnly = newValue.filter { $0.isNumber }
                        if digitsOnly != newValue {
                            text.wrappedValue = digitsOnly
                        }
                    }
                Text("px")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isValid ? Color.secondary.opacity(0.2) : Color.red.opacity(0.7), lineWidth: 1)
        )
    }

    private var dropZoneSection: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(
                    vm.isDropTargeted
                        ? Color.accentColor.opacity(0.14)
                        : Color.secondary.opacity(0.06)
                )

            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    vm.isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: vm.isDropTargeted ? 2.5 : 1.5, dash: [8, 6])
                )

            if vm.isProcessing {
                VStack(spacing: 12) {
                    if vm.totalCount > 0 {
                        ProgressView(value: vm.progressFraction)
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 320)
                    } else {
                        ProgressView()
                            .controlSize(.regular)
                    }

                    Text(vm.currentStatus)
                        .font(.headline)

                    Button("Cancel", role: .destructive) {
                        vm.cancel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(24)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: vm.isDropTargeted ? "arrow.down.circle.fill" : "photo.on.rectangle.angled")
                        .font(.system(size: 38, weight: .regular))
                        .foregroundStyle(vm.isDropTargeted ? Color.accentColor : Color.secondary)
                        .symbolEffect(.bounce, value: vm.isDropTargeted)

                    Text(vm.isDropTargeted ? "Release to resize images" : "Drop images or folders here")
                        .font(.headline)

                    Text("Supports JPG, PNG, WebP, GIF, TIFF, BMP · Folders scanned recursively")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button {
                        vm.chooseFilesAndFolders()
                    } label: {
                        Label("Choose Files or Folders…", systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(!vm.hasValidSizes)
                    .padding(.top, 4)
                }
                .padding(24)
            }
        }
        .frame(minHeight: 165, maxHeight: vm.logs.isEmpty && !vm.isProcessing ? .infinity : 190)
        .animation(.easeInOut(duration: 0.15), value: vm.isDropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $vm.isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private var resultsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                statPill(label: "Resized", count: vm.resizedCount, color: .green)
                statPill(label: "Skipped", count: vm.skippedCount, color: .secondary)
                if vm.failedCount > 0 {
                    statPill(label: "Failed", count: vm.failedCount, color: .red)
                }

                Spacer()

                Toggle("Show skipped", isOn: $vm.showSkipped)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Button("Clear") {
                    vm.clearLogs()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(vm.isProcessing)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(vm.filteredLogs) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: iconName(for: entry.kind))
                                    .foregroundStyle(iconColor(for: entry.kind))
                                    .font(.caption)
                                Text(entry.message)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(entry.kind == .skipped ? .secondary : .primary)
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .id(entry.id)
                            .padding(.vertical, 1)
                        }
                    }
                    .padding(10)
                }
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
                )
                .onChange(of: vm.logs.count) { _, _ in
                    if let last = vm.filteredLogs.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func statPill(label: String, count: Int, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text("\(label): \(count)")
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
    }

    private func iconName(for kind: LogEntry.Kind) -> String {
        switch kind {
        case .resized: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        case .failed: return "xmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private func iconColor(for kind: LogEntry.Kind) -> Color {
        switch kind {
        case .resized: return .green
        case .skipped: return .secondary
        case .failed: return .red
        case .info: return .accentColor
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in fileProviders {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                var resolvedURL: URL?
                if let url = item as? URL {
                    resolvedURL = url
                } else if let data = item as? Data {
                    resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else if let str = item as? String {
                    resolvedURL = URL(string: str)
                }
                if let resolvedURL, resolvedURL.isFileURL {
                    lock.lock()
                    urls.append(resolvedURL)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            Task { @MainActor in
                vm.processURLs(urls)
            }
        }
        return true
    }
}

// MARK: - App Entry Point

@main
struct ImageResizerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var vm = ResizerViewModel.shared

    var body: some Scene {
        WindowGroup("Image Resizer") {
            ContentView(vm: vm)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 520, height: 560)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
