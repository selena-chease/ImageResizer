import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Models

enum ToolMode: String, CaseIterable, Identifiable {
    case resize
    case crop
    case convert

    var id: Self { self }

    var title: String {
        switch self {
        case .resize: return "Resize"
        case .crop: return "Crop"
        case .convert: return "Convert"
        }
    }

    var pastTense: String {
        switch self {
        case .resize: return "Resized"
        case .crop: return "Cropped"
        case .convert: return "Converted"
        }
    }

    var summary: String {
        switch self {
        case .resize: return "Resize images larger than Max Size down to Target Size in-place."
        case .crop: return "Crop images to an aspect ratio in-place, keeping the center."
        case .convert: return "Save a high-quality copy in another format, keeping Finder tags."
        }
    }

    var supportedFormats: String {
        switch self {
        case .resize, .crop: return "JPG, PNG, WebP, GIF, TIFF, BMP"
        case .convert: return "JPG, PNG, WebP, HEIC, AVIF, GIF, TIFF, BMP"
        }
    }

    var contentTypes: [UTType] {
        let common: [UTType] = [.jpeg, .png, .webP, .gif, .tiff, .bmp, .folder]
        guard self == .convert else { return common }
        return common + [.heic, .heif] + [UTType("public.avif")].compactMap { $0 }
    }
}

struct AspectRatio: Identifiable, Hashable {
    let value: String
    let label: String

    var id: String { value }

    init(_ value: String, label: String? = nil) {
        self.value = value
        self.label = label ?? value
    }

    static let square = [AspectRatio("1:1", label: "1:1 (Square)")]
    static let landscape = ["5:4", "4:3", "3:2", "16:10", "16:9", "2:1", "21:9"].map { AspectRatio($0) }
        + [AspectRatio("43:24", label: "5504×3072 (43:24)")]
    static let portrait = ["4:5", "3:4", "2:3", "10:16", "9:16"].map { AspectRatio($0) }
}

enum OutputFormat: String, CaseIterable, Identifiable {
    case jpeg, png, webp, heic, avif, tiff, gif, bmp

    var id: Self { self }

    var label: String {
        self == .webp ? "WebP" : rawValue.uppercased()
    }

    var detail: String {
        switch self {
        case .jpeg: return "Quality 95 · transparency becomes white"
        case .png: return "Lossless · keeps transparency"
        case .webp: return "Quality 95 · keeps transparency"
        case .heic: return "Quality 95 · keeps transparency"
        case .avif: return "Quality 90 · keeps transparency"
        case .tiff: return "Lossless · keeps transparency"
        case .gif: return "Limited to 256 colors"
        case .bmp: return "Uncompressed · transparency becomes white"
        }
    }
}

struct LogEntry: Identifiable, Hashable {
    enum Kind: String {
        case info
        case processed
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
    let processed: Int?
    let skipped: Int?
    let failed: Int?
    let message: String?
}

// MARK: - ViewModel

@MainActor
final class ResizerViewModel: ObservableObject {
    static let shared = ResizerViewModel()

    @AppStorage("toolMode") var mode: ToolMode = .resize
    @AppStorage("cropAspect") var cropAspect: String = "16:9"
    @AppStorage("convertFormat") var convertFormat: OutputFormat = .jpeg
    @AppStorage("maxSizeText") var maxSizeText: String = ""
    @AppStorage("targetSizeText") var targetSizeText: String = "1376"
    @AppStorage("showSkipped") var showSkipped: Bool = true

    @Published var isProcessing: Bool = false
    @Published var isDropTargeted: Bool = false
    @Published var totalCount: Int = 0
    @Published var processedCount: Int = 0
    @Published var successCount: Int = 0
    @Published var skippedCount: Int = 0
    @Published var failedCount: Int = 0
    @Published var currentStatus: String = "Ready"
    @Published var errorBanner: String?
    @Published var logs: [LogEntry] = []
    /// The mode of the job whose results are shown, which may differ from the selected tab.
    @Published private(set) var jobMode: ToolMode = .resize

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

    var canProcess: Bool {
        mode != .resize || hasValidSizes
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
        successCount = 0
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
        panel.title = "Choose Images or Folders to \(mode.title)"
        panel.prompt = mode.title
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = mode.contentTypes
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            processURLs(panel.urls)
        }
    }

    func processURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isProcessing else {
            errorBanner = "A job is already running. Wait for it to finish or cancel it first."
            return
        }
        let modeArgs: [String]
        switch mode {
        case .resize:
            guard isMaxSizeValid, let targetPx = targetSize else {
                errorBanner = "Please enter a valid positive pixel value for Target Size (and Max Size, if set)."
                return
            }
            modeArgs = ["--target-size", String(targetPx)]
                + (maxSize.map { ["--max-size", String($0)] } ?? [])
        case .crop:
            modeArgs = ["--aspect", cropAspect]
        case .convert:
            modeArgs = ["--format", convertFormat.rawValue]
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
        jobMode = mode
        isProcessing = true
        totalCount = 0
        processedCount = 0
        successCount = 0
        skippedCount = 0
        failedCount = 0
        currentStatus = "Scanning files…"
        logs.removeAll()

        let filePaths = urls.map { $0.path }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = ["-u", scriptPath, "--mode", mode.rawValue, "--json"] + modeArgs + filePaths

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
                            ? "Image script exited with status \(proc.terminationStatus)."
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
            errorBanner = "Could not start image script: \(error.localizedDescription)"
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
            case "processed":
                successCount += 1
                kind = .processed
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
            if let p = event.processed { successCount = p }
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
            modePicker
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

    private var modePicker: some View {
        Picker("Tool", selection: $vm.mode) {
            ForEach(ToolMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(vm.isProcessing)
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(vm.mode.title) Images")
                    .font(.title2.weight(.semibold))
                Text(vm.mode.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if vm.mode == .resize {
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
    }

    private var settingsSection: some View {
        Group {
            switch vm.mode {
            case .resize: resizeSettings
            case .crop: cropSettings
            case .convert: convertSettings
            }
        }
        .disabled(vm.isProcessing)
    }

    private var cropSettings: some View {
        optionCard(title: "Aspect Ratio", subtitle: "Edges are cut evenly around the center") {
            Picker("Aspect Ratio", selection: $vm.cropAspect) {
                Section { ratioOptions(AspectRatio.square) }
                Section("Landscape") { ratioOptions(AspectRatio.landscape) }
                Section("Portrait") { ratioOptions(AspectRatio.portrait) }
            }
        }
    }

    private func ratioOptions(_ ratios: [AspectRatio]) -> some View {
        ForEach(ratios) { ratio in
            Text(ratio.label).tag(ratio.value)
        }
    }

    private var convertSettings: some View {
        optionCard(title: "Output Format", subtitle: vm.convertFormat.detail) {
            Picker("Output Format", selection: $vm.convertFormat) {
                ForEach(OutputFormat.allCases) { format in
                    Text(format.label).tag(format)
                }
            }
        }
    }

    private func optionCard<Control: View>(
        title: String,
        subtitle: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            control()
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 220, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    private var resizeSettings: some View {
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

                    Text(vm.isDropTargeted ? "Release to \(vm.mode.title.lowercased()) images" : "Drop images or folders here")
                        .font(.headline)

                    Text("Supports \(vm.mode.supportedFormats) · Folders scanned recursively")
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
                    .disabled(!vm.canProcess)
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
                statPill(label: vm.jobMode.pastTense, count: vm.successCount, color: .green)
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
        case .processed: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        case .failed: return "xmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    private func iconColor(for kind: LogEntry.Kind) -> Color {
        switch kind {
        case .processed: return .green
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
