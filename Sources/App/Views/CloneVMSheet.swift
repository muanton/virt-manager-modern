import SwiftUI
import DomainModel
import LibvirtKit

struct CloneVMContext: Identifiable {
    let session: ConnectionSession
    let domain: DomainSummary
    var id: String { domain.uuid }
}

/// Clones a shut-off VM: new name/UUID, regenerated MACs and NVRAM, and a
/// per-disk choice of Clone (full copy in the same pool) / Share / Skip.
struct CloneVMSheet: View {
    @ObservedObject var session: ConnectionSession
    let domain: DomainSummary
    var onCloned: (String) -> Void = { _ in }   // new VM uuid

    @Environment(\.dismiss) private var dismiss

    enum DiskAction: String, CaseIterable, Identifiable {
        case clone = "Clone", share = "Share", skip = "Skip"
        var id: String { rawValue }
    }
    private struct DiskRow: Identifiable {
        let key: String          // DiskInfo.sourceKey — what xmlForClone remaps
        let label: String
        let clonePath: String?   // host path to copy from; nil → can't be copied
        let isCDROM: Bool
        var id: String { key }
        var actions: [DiskAction] { clonePath == nil ? [.share, .skip] : DiskAction.allCases }
    }

    @State private var newName = ""
    @State private var rows: [DiskRow] = []
    @State private var actions: [String: DiskAction] = [:]
    @State private var loaded = false
    @State private var working = false
    @State private var progress = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Clone “\(domain.name)”").font(.title2).bold()
                Text("Creates an independent copy with a new UUID and MAC addresses.")
                    .foregroundStyle(.secondary)
            }
            .padding([.top, .horizontal])

            Form {
                if isRunning {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Label("The VM is running — cloning needs it shut off so the disks are consistent.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Shut Down Now") {
                                Task { try? await session.perform(.shutdown, on: domain.uuid) }
                            }
                        }
                        Text("This dialog unlocks automatically once the VM is off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent("New name") {
                        TextField("", text: $newName).frame(maxWidth: 260)
                    }
                    if nameTaken {
                        Label("A VM with this name already exists", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Section("Storage") {
                    if !loaded {
                        ProgressView().controlSize(.small)
                    } else if rows.isEmpty {
                        Text("This VM has no disks.").foregroundStyle(.secondary)
                    } else {
                        ForEach(rows) { row in
                            LabeledContent {
                                Picker("", selection: Binding(
                                    get: { actions[row.key] ?? .share },
                                    set: { actions[row.key] = $0 })) {
                                    ForEach(row.actions) { Text($0.rawValue).tag($0) }
                                }
                                .labelsHidden().pickerStyle(.segmented).fixedSize()
                            } label: {
                                Text(row.label).font(.callout)
                                    .lineLimit(1).truncationMode(.middle)
                                if row.isCDROM {
                                    Text("CD-ROM media").font(.caption).foregroundStyle(.secondary)
                                } else if row.clonePath == nil {
                                    Text("Not in a storage pool — can only be shared or skipped")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text("Clone copies the disk in its pool · Share reuses the same file (careful with writable disks) · Skip detaches it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if working, !progress.isEmpty {
                    Section { Label(progress, systemImage: "hourglass").foregroundStyle(.secondary) }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.callout) }
                }
            }
            .formStyle(.grouped)
            .textFieldStyle(.roundedBorder)

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "Cloning…" : "Clone") { clone() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(working || !loaded || newName.isEmpty || nameTaken || isRunning)
            }
            .padding()
        }
        .frame(width: 560)
        .task { await load() }
    }

    /// Live state — session.domains is @Published, so the sheet unlocks the
    /// moment the VM finishes shutting down.
    private var isRunning: Bool {
        session.domain(uuid: domain.uuid)?.isActive ?? domain.isActive
    }

    private var nameTaken: Bool {
        session.domains.contains { $0.name == newName }
    }

    private func load() async {
        newName = uniqueName(base: "\(domain.name)-clone")
        await session.loadHostResources()   // volumes, to resolve pool/volume disks
        let cfg: DomainConfig
        do {
            cfg = try DomainConfig(xml: try await session.editingDomainXML(uuid: domain.uuid))
        } catch let err {
            error = err.localizedDescription
            loaded = true
            return
        }
        var newRows: [DiskRow] = []
        for d in cfg.disks {
            guard let key = d.sourceKey, let src = d.source,
                  !newRows.contains(where: { $0.key == key }) else { continue }
            let path: String?
            if let pool = d.pool {
                path = session.volumes.first { $0.pool == pool && $0.name == src }?.path
            } else {
                path = src.hasPrefix("/") ? src : nil
            }
            let row = DiskRow(key: key, label: path ?? key, clonePath: path, isCDROM: d.device == "cdrom")
            newRows.append(row)
            // Copy writable OS/data disks; share media, read-only/shareable disks
            // and anything that can't be copied.
            let copy = !row.isCDROM && path != nil && !d.readOnly && !d.shareable
            actions[key] = copy ? .clone : .share
        }
        rows = newRows
        loaded = true
    }

    private func uniqueName(base: String) -> String {
        var name = base
        var i = 2
        while session.domains.contains(where: { $0.name == name }) {
            name = "\(base)-\(i)"; i += 1
        }
        return name
    }

    private func clone() {
        working = true
        error = nil
        Task {
            defer { working = false }
            // Re-read the saved definition now: the sheet may have been opened
            // while the VM was running (live XML carries runtime-only state).
            let config: DomainConfig
            do {
                config = try DomainConfig(xml: try await session.editingDomainXML(uuid: domain.uuid))
            } catch let err {
                error = err.localizedDescription
                return
            }
            var pathMap: [String: String] = [:]
            for row in rows {
                switch actions[row.key] ?? .share {
                case .share:
                    continue
                case .skip:
                    pathMap[row.key] = ""   // empty drive (CD-ROM) or detached disk
                case .clone:
                    guard let src = row.clonePath else { continue }
                    progress = "Copying \((src as NSString).lastPathComponent)…"
                    let volName = cloneVolumeName(src)
                    do {
                        pathMap[row.key] = try await session.cloneVolume(path: src, newName: volName)
                    } catch let err {
                        error = err.localizedDescription
                        return
                    }
                }
            }
            progress = "Defining \(newName)…"
            let xml = config.xmlForClone(newName: newName, diskPathMap: pathMap)
            do {
                let uuid = try await session.defineAndReturnUUID(xml)
                onCloned(uuid)
                dismiss()
            } catch let err {
                error = err.localizedDescription
            }
        }
    }

    private func cloneVolumeName(_ path: String) -> String {
        let file = (path as NSString).lastPathComponent
        let ext = (file as NSString).pathExtension
        let stem = (file as NSString).deletingPathExtension
        return ext.isEmpty ? "\(stem)-\(newName)" : "\(stem)-\(newName).\(ext)"
    }
}
