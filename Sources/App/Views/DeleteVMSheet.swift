import SwiftUI
import DomainModel
import LibvirtKit

/// What the delete sheet is acting on. Identifiable for `.sheet(item:)`.
struct DeleteVMContext: Identifiable {
    let session: ConnectionSession
    let domain: DomainSummary
    var id: String { domain.uuid }
}

/// virt-manager-style VM deletion: shows the VM's storage with per-file
/// checkboxes (writable disks pre-checked, CD-ROM media not), forces a running
/// VM off first, and undefines with full metadata cleanup.
struct DeleteVMSheet: View {
    @ObservedObject var session: ConnectionSession
    let domain: DomainSummary
    /// Called after successful deletion (so the parent can clear selection).
    var onDeleted: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    private struct StorageRow: Identifiable {
        let path: String
        let isCDROM: Bool
        let volume: StorageVolume?   // nil → not in any pool, can't delete
        var readOnly = false
        var shareable = false
        var usedBy: [String] = []    // other VMs referencing the same storage
        var id: String { path }
    }

    @State private var rows: [StorageRow] = []
    @State private var checked: Set<String> = []
    @State private var loaded = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Delete “\(domain.name)”?").font(.title2).bold()
                Text("This permanently removes the VM definition from \(session.config.name).")
                    .foregroundStyle(.secondary)
            }
            .padding([.top, .horizontal])

            Form {
                if domain.isActive {
                    Section {
                        Label("The VM is running — it will be forced off first.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                Section("Also delete storage") {
                    if !loaded {
                        ProgressView().controlSize(.small)
                    } else if rows.isEmpty {
                        Text("This VM has no file-backed storage.").foregroundStyle(.secondary)
                    } else {
                        ForEach(rows) { row in storageRow(row) }
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.callout) }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(role: .destructive) { deleteNow() } label: {
                    Text(working ? "Deleting…" : deleteButtonTitle)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(working || !loaded)
            }
            .padding()
        }
        .frame(width: 520)
        .task { await load() }
    }

    private func storageRow(_ row: StorageRow) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if row.volume != nil {
                Toggle("", isOn: Binding(
                    get: { checked.contains(row.path) },
                    set: { on in if on { checked.insert(row.path) } else { checked.remove(row.path) } }))
                    .labelsHidden()
            } else {
                Toggle("", isOn: .constant(false)).labelsHidden().disabled(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(row.path).font(.callout).lineLimit(1).truncationMode(.middle)
                if !row.usedBy.isEmpty {
                    Text("Also used by \(row.usedBy.joined(separator: ", ")) — deleting it breaks that VM.")
                        .font(.caption).foregroundStyle(.orange)
                } else if row.shareable || row.readOnly {
                    Text(row.shareable ? "Shareable disk" : "Read-only disk")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    if row.isCDROM { Text("CD-ROM media").font(.caption).foregroundStyle(.secondary) }
                    if let vol = row.volume {
                        Text("\(vol.pool) · \(ByteCountFormatter.string(fromByteCount: Int64(vol.capacityBytes), countStyle: .binary))")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Not managed by libvirt — the file will be left in place.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var deleteButtonTitle: String {
        checked.isEmpty ? "Delete VM"
        : "Delete VM and \(checked.count) file\(checked.count == 1 ? "" : "s")"
    }

    private func load() async {
        await session.loadHostResources()
        do {
            let cfg = try DomainConfig(xml: try await session.domainXML(uuid: domain.uuid))
            // A running VM's saved definition can hold disks the live one doesn't.
            var disks = cfg.disks
            if domain.isActive, let saved = try? DomainConfig(xml: await session.domainPersistentXML(uuid: domain.uuid)) {
                disks += saved.disks
            }
            // Two pools can list the same path (or none) — never trap on duplicates.
            let volumesByPath = Dictionary(session.volumes.filter { !$0.path.isEmpty }.map { ($0.path, $0) },
                                           uniquingKeysWith: { first, _ in first })
            let usage = await otherDomainsUsage()

            var seen = Set<String>()
            rows = disks.compactMap { d in
                guard let path = resolvedPath(d), seen.insert(path).inserted else { return nil }
                return StorageRow(path: path, isCDROM: d.device == "cdrom",
                                  volume: volumesByPath[path], readOnly: d.readOnly,
                                  shareable: d.shareable, usedBy: usage[path] ?? [])
            }
            // Pre-check only storage that is this VM's alone: writable, not
            // shareable, and not referenced by any other VM (e.g. a clone's shared disk).
            checked = Set(rows.filter {
                !$0.isCDROM && $0.volume != nil && !$0.readOnly && !$0.shareable && $0.usedBy.isEmpty
            }.map(\.path))
            loaded = true
            return
        } catch let err {
            error = err.localizedDescription
            loaded = true
        }
    }

    /// Host path of a disk's storage: file/block path, or a pool volume's path.
    private func resolvedPath(_ d: DiskInfo) -> String? {
        guard let src = d.source, !src.isEmpty else { return nil }
        if let pool = d.pool {
            return session.volumes.first { $0.pool == pool && $0.name == src }?.path
        }
        return src.hasPrefix("/") ? src : nil
    }

    /// Storage path → names of the other VMs on this host that reference it.
    private func otherDomainsUsage() async -> [String: [String]] {
        var usage: [String: [String]] = [:]
        for other in session.domains where other.uuid != domain.uuid {
            guard let xml = try? await session.domainXML(uuid: other.uuid),
                  let cfg = try? DomainConfig(xml: xml) else { continue }
            for path in Set(cfg.disks.compactMap(resolvedPath)) {
                usage[path, default: []].append(other.name)
            }
        }
        return usage
    }

    private func deleteNow() {
        working = true
        Task {
            defer { working = false }
            do {
                let warning = try await session.deleteVM(uuid: domain.uuid,
                                                         deleteStoragePaths: Array(checked))
                onDeleted()
                if let warning {
                    error = warning
                } else {
                    dismiss()
                }
            } catch let err {
                error = err.localizedDescription
            }
        }
    }
}
