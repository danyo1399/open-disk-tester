import DriveTesterCore
import SwiftUI

struct TestView: View {
    @ObservedObject var session: TestSession

    var body: some View {
        Group {
            if session.state == .idle {
                TestSetupView(session: session)
            } else {
                TestRunView(session: session)
            }
        }
        .alert("Cannot start the test", isPresented: Binding(get: { session.errorMessage != nil },
                                                              set: { if !$0 { session.errorMessage = nil } })) {
            Button("OK", role: .cancel) { session.errorMessage = nil }
        } message: {
            Text(session.errorMessage ?? "")
        }
    }
}

struct TestSetupView: View {
    @ObservedObject var session: TestSession
    @State private var showAdvanced = false

    private var drive: Drive { session.drive }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionBox(title: "Test plan", systemImage: "list.bullet.clipboard") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Profile", selection: $session.profile) {
                            ForEach(TestProfile.allCases) { Text($0.displayName).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Text(session.profile.summary).font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(6)
                }

                SectionBox(title: "Where to test", systemImage: "externaldrive") {
                    VStack(alignment: .leading, spacing: 8) {
                        if drive.volumes.isEmpty && session.customFolder == nil {
                            Text("No volume is mounted, so only the surface tests can run. Mount a volume or choose a folder to enable file-level tests.")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Volume", selection: $session.selectedVolumeID) {
                                ForEach(drive.volumes) { v in
                                    Text("\(v.name) — \(ByteFormat.decimal(v.availableBytes)) free\(v.isWritable ? "" : " (read-only)")")
                                        .tag(Optional(v.id))
                                }
                            }
                            .disabled(session.customFolder != nil)
                        }
                        HStack {
                            if let folder = session.customFolder {
                                Label(folder, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                                Button("Use Volume Instead") { session.customFolder = nil }
                            } else if let dir = session.configuration.testDirectory {
                                Text("Test files go to: \(dir)").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button("Choose Folder…") { session.chooseFolder() }
                        }
                        if drive.isBootDrive {
                            Text("This is your startup disk. File-level tests use free space on the Data volume; keep enough space free for macOS while testing.")
                                .font(.callout).foregroundStyle(.orange)
                        }
                    }
                    .padding(6)
                }

                SectionBox(title: "Tests", systemImage: "checklist") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(StageKind.allCases) { stage in
                            StageToggle(session: session, stage: stage)
                        }
                        if session.isStageEnabled(.surfaceWrite) {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("The destructive surface test ERASES EVERYTHING on \(drive.name) (\(drive.bsdName ?? "")). All volumes on the disk will be unmounted.",
                                      systemImage: "exclamationmark.octagon.fill")
                                    .foregroundStyle(.red)
                                HStack {
                                    Text("Type \(drive.bsdName ?? "the disk name") to confirm:")
                                    TextField(drive.bsdName ?? "", text: $session.eraseConfirmation)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 140)
                                }
                                Picker("Patterns", selection: $session.configuration.surface.writePatterns) {
                                    Text("Address-stamped random (1 pass)").tag([SurfacePattern.stamped])
                                    Text("0xAA, 0x55, 0xFF, 0x00 + random (5 passes)").tag(SurfacePattern.exhaustiveSequence)
                                }
                                .frame(maxWidth: 460)
                            }
                            .padding(10)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }
                        if session.configuration.requiresRoot {
                            Label("Surface tests read the raw device and macOS will ask for an administrator password.",
                                  systemImage: "lock.shield")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(6)
                }

                SectionBox(title: "Repeat", systemImage: "repeat") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Mode", selection: $session.loopChoice) {
                            ForEach(LoopChoice.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.radioGroup)
                        switch session.loopChoice {
                        case .passes:
                            Stepper("Passes: \(session.loopPasses)", value: $session.loopPasses, in: 1...1000)
                        case .duration:
                            Stepper("Duration: \(String(format: "%.1f", session.loopHours)) hours", value: $session.loopHours, in: 0.5...720, step: 0.5)
                        case .untilFailure:
                            Text("Runs the whole plan over and over with fresh data each pass. It stops at the first failure, or when you press Stop. Your Mac will not sleep while testing.")
                                .font(.callout).foregroundStyle(.secondary)
                        case .once:
                            EmptyView()
                        }
                        if session.loopChoice == .passes || session.loopChoice == .duration {
                            Toggle("Stop at the first failed pass", isOn: $session.configuration.stopOnFailure)
                        }
                    }
                    .padding(6)
                }

                DisclosureGroup("Advanced options", isExpanded: $showAdvanced) {
                    AdvancedOptionsView(configuration: $session.configuration)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 4)

                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Writes about \(ByteFormat.decimal(session.estimatedWriteBytes)) per pass")
                        if !session.validationErrors.isEmpty {
                            ForEach(session.validationErrors, id: \.self) { e in
                                Text(e).font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        session.start()
                    } label: {
                        Label(session.isStageEnabled(.surfaceWrite) ? "Erase and Test" : "Start Test", systemImage: "play.fill")
                            .padding(.horizontal, 8)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .tint(session.isStageEnabled(.surfaceWrite) ? Color.red : Color.accentColor)
                    .disabled(!session.validationErrors.isEmpty)
                    .keyboardShortcut(.return, modifiers: [.command])
                }
            }
            .padding(20)
        }
    }
}

struct StageToggle: View {
    @ObservedObject var session: TestSession
    let stage: StageKind

    var body: some View {
        let unavailable = session.stageAvailability(stage)
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { session.isStageEnabled(stage) },
                                     set: { session.setStage(stage, enabled: $0) }))
                .labelsHidden()
                .disabled(unavailable != nil && !session.isStageEnabled(stage))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(stage.displayName).fontWeight(.medium)
                    if stage.requiresRawDevice { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary).help("Needs administrator rights") }
                    if stage.isDestructive { Text("DESTRUCTIVE").font(.caption2.bold()).foregroundStyle(.red) }
                }
                Text(stage.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let why = unavailable { Text(why).font(.caption).foregroundStyle(.orange) }
            }
        }
    }
}

struct AdvancedOptionsView: View {
    @Binding var configuration: TestConfiguration

    var body: some View {
        Form {
            Section("Fill & verify") {
                HStack {
                    Slider(value: $configuration.fill.fraction, in: 0.05...1, step: 0.05) { Text("Fill free space") }
                    Text("\(Int(configuration.fill.fraction * 100))%").monospacedDigit().frame(width: 44)
                }
                HStack {
                    Toggle("Limit amount written", isOn: Binding(get: { configuration.fill.maxBytes != nil },
                                                                set: { configuration.fill.maxBytes = $0 ? 64 << 30 : nil }))
                    if configuration.fill.maxBytes != nil {
                        Stepper("\(ByteFormat.string(configuration.fill.maxBytes ?? 0, decimals: 0))",
                                value: Binding(get: { Double((configuration.fill.maxBytes ?? 0) >> 30) },
                                               set: { configuration.fill.maxBytes = UInt64(max(1, $0)) << 30 }),
                                in: 1...65536, step: 8)
                    }
                }
                Toggle("Keep test files after the test", isOn: $configuration.fill.keepFiles)
            }
            Section("Random I/O") {
                Stepper("Duration: \(Int(configuration.randomIO.durationSeconds)) s", value: $configuration.randomIO.durationSeconds, in: 5...86_400, step: 15)
                Stepper("Threads: \(configuration.randomIO.threads)", value: $configuration.randomIO.threads, in: 1...64)
                Stepper("Read share: \(configuration.randomIO.readPercent)%", value: $configuration.randomIO.readPercent, in: 0...100, step: 10)
                Picker("Block size", selection: $configuration.randomIO.blockBytes) {
                    Text("4 KiB").tag(4096)
                    Text("16 KiB").tag(16_384)
                    Text("64 KiB").tag(65_536)
                    Text("1 MiB").tag(1 << 20)
                }
                Picker("Test file size", selection: $configuration.randomIO.fileBytes) {
                    Text("256 MiB").tag(UInt64(256 << 20))
                    Text("1 GiB").tag(UInt64(1 << 30))
                    Text("4 GiB").tag(UInt64(4 << 30))
                    Text("16 GiB").tag(UInt64(16 << 30))
                    Text("64 GiB").tag(UInt64(64 << 30))
                }
            }
            Section("Metadata & flush") {
                Stepper("Directories: \(configuration.metadata.directories)", value: $configuration.metadata.directories, in: 1...1000, step: 5)
                Stepper("Files per directory: \(configuration.metadata.filesPerDirectory)", value: $configuration.metadata.filesPerDirectory, in: 1...10_000, step: 50)
                Stepper("Flush iterations: \(configuration.flush.iterations)", value: $configuration.flush.iterations, in: 10...100_000, step: 50)
            }
            Section("Thresholds") {
                Stepper("Slow I/O warning: \(Int(configuration.slowIOThresholdMs)) ms", value: $configuration.slowIOThresholdMs, in: 50...60_000, step: 50)
                Stepper("Stall error: \(Int(configuration.stallThresholdMs / 1000)) s", value: $configuration.stallThresholdMs, in: 1000...600_000, step: 1000)
                Toggle("Monitor SMART / health between passes", isOn: $configuration.monitorDiagnostics)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
    }
}
