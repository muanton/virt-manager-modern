import XCTest
@testable import DomainModel

final class DomainConfigTests: XCTestCase {
    let sample = """
    <domain type='qemu'>
      <name>web1</name>
      <uuid>11111111-2222-3333-4444-555555555555</uuid>
      <memory unit='KiB'>2097152</memory>
      <currentMemory unit='KiB'>1048576</currentMemory>
      <vcpu>2</vcpu>
      <os>
        <type arch='x86_64'>hvm</type>
        <boot dev='hd'/>
        <boot dev='network'/>
      </os>
      <devices>
        <disk type='file' device='disk'>
          <driver name='qemu' type='qcow2'/>
          <source file='/var/lib/libvirt/images/web1.qcow2'/>
          <target dev='vda' bus='virtio'/>
        </disk>
        <interface type='network'>
          <source network='default'/>
          <model type='virtio'/>
          <mac address='52:54:00:aa:bb:cc'/>
        </interface>
        <graphics type='vnc' port='5901' autoport='no' listen='127.0.0.1' passwd='secret'/>
      </devices>
    </domain>
    """

    func testParsing() throws {
        let c = try DomainConfig(xml: sample)
        XCTAssertEqual(c.name, "web1")
        XCTAssertEqual(c.vcpu, 2)
        XCTAssertEqual(c.memoryKiB, 2097152)
        XCTAssertEqual(c.currentMemoryKiB, 1048576)
        XCTAssertEqual(c.bootDevices, ["hd", "network"])
        XCTAssertEqual(c.disks.count, 1)
        XCTAssertEqual(c.disks.first?.target, "vda")
        XCTAssertEqual(c.disks.first?.bus, "virtio")
        XCTAssertEqual(c.interfaces.first?.mac, "52:54:00:aa:bb:cc")
        let g = try XCTUnwrap(c.graphics)
        XCTAssertEqual(g.kind, .vnc)
        XCTAssertEqual(g.port, 5901)
        XCTAssertEqual(g.listen, "127.0.0.1")
        XCTAssertEqual(g.password, "secret")
        XCTAssertTrue(g.listensOnLoopback)
    }

    func testRoundTripMutation() throws {
        var c = try DomainConfig(xml: sample)
        c.vcpu = 4
        c.currentMemoryKiB = 524288
        c.bootDevices = ["network", "hd"]
        let out = c.xmlString()

        // Re-parse the serialized output and confirm the edits stuck and the
        // rest of the document survived.
        let c2 = try DomainConfig(xml: out)
        XCTAssertEqual(c2.vcpu, 4)
        XCTAssertEqual(c2.currentMemoryKiB, 524288)
        XCTAssertEqual(c2.bootDevices, ["network", "hd"])
        XCTAssertEqual(c2.disks.count, 1)
        XCTAssertEqual(c2.graphics?.port, 5901)
    }

    func testVideoModelAndVirtioSwitch() throws {
        let qxl = """
        <domain type='qemu'>
          <name>vm</name>
          <devices>
            <video>
              <model type='qxl' ram='65536' vram='65536' vgamem='16384' heads='1' primary='yes'/>
            </video>
          </devices>
        </domain>
        """
        let c = try DomainConfig(xml: qxl)
        XCTAssertEqual(c.videoModel, "qxl")

        let newXML = try XCTUnwrap(c.xmlSwitchingVideoToVirtio())
        let c2 = try DomainConfig(xml: newXML)
        XCTAssertEqual(c2.videoModel, "virtio")
        // qxl-only attributes are dropped
        XCTAssertFalse(newXML.contains("vram="))
        XCTAssertFalse(newXML.contains("vgamem="))
        // non-qxl attributes kept
        XCTAssertTrue(newXML.contains("primary='yes'") || newXML.contains("primary=\"yes\""))
    }

    func testDeviceListAddRemove() throws {
        let c = try DomainConfig(xml: sample)
        var list = c.deviceList()
        XCTAssertTrue(list.contains { $0.id == "disk-0" && $0.kind == .disk })
        XCTAssertTrue(list.contains { $0.id == "interface-0" && $0.kind == .interface })
        XCTAssertTrue(list.contains { $0.kind == .graphics })

        try c.appendDeviceXML(DeviceBuilder.interface(
            sourceKind: "network", source: "default", model: "e1000", mac: nil))
        XCTAssertEqual(c.deviceList().filter { $0.kind == .interface }.count, 2)

        c.removeDevice(id: "disk-0")
        XCTAssertEqual(c.deviceList().filter { $0.kind == .disk }.count, 0)

        // serialized output re-parses with the mutations intact
        let c2 = try DomainConfig(xml: c.xmlString())
        XCTAssertEqual(c2.deviceList().filter { $0.kind == .interface }.count, 2)
    }

    func testSetDeviceXMLUpdatesDiskBus() throws {
        let c = try DomainConfig(xml: sample)
        var disk = try XCTUnwrap(c.disk(id: "disk-0"))
        XCTAssertEqual(disk.bus, "virtio")
        disk.bus = "sata"
        disk.target = "sda"
        try c.setDeviceXML(id: "disk-0", DeviceBuilder.disk(from: disk))
        let updated = try XCTUnwrap(c.disk(id: "disk-0"))
        XCTAssertEqual(updated.bus, "sata")
        XCTAssertEqual(updated.target, "sda")
    }

    func testSchemaFieldRoundTrips() throws {
        let c = try DomainConfig(xml: sample)

        // childAttr on the disk driver
        c.setField(deviceID: "disk-0", .childAttr(child: "driver", attr: "cache"), string: "writeback")
        XCTAssertEqual(c.fieldString(deviceID: "disk-0", .childAttr(child: "driver", attr: "cache")), "writeback")

        // boolChild toggle
        XCTAssertFalse(c.fieldBool(deviceID: "disk-0", .boolChild("readonly")))
        c.setField(deviceID: "disk-0", .boolChild("readonly"), bool: true)
        XCTAssertTrue(c.fieldBool(deviceID: "disk-0", .boolChild("readonly")))
        c.setField(deviceID: "disk-0", .boolChild("readonly"), bool: false)
        XCTAssertFalse(c.fieldBool(deviceID: "disk-0", .boolChild("readonly")))

        // attr on graphics
        c.setField(deviceID: "graphics-0", .attr("passwd"), string: "secret")
        XCTAssertEqual(c.fieldString(deviceID: "graphics-0", .attr("passwd")), "secret")

        // composite interface source
        c.setInterfaceSource(deviceID: "interface-0", type: "bridge", source: "br0")
        XCTAssertEqual(c.fieldString(deviceID: "interface-0", .attr("type")), "bridge")
        XCTAssertEqual(c.nic(id: "interface-0")?.source, "br0")

        // serializes + reparses cleanly
        _ = try DomainConfig(xml: c.xmlString())
    }

    func testDefaultDeviceXMLAppends() throws {
        let c = try DomainConfig(xml: sample)
        for kind in [DeviceKind.sound, .input, .watchdog, .rng, .tpm, .channel] {
            let xml = try XCTUnwrap(DeviceBuilder.defaultXML(for: kind))
            try c.appendDeviceXML(xml)
        }
        let c2 = try DomainConfig(xml: c.xmlString())
        XCTAssertTrue(c2.deviceList().contains { $0.kind == .watchdog })
        XCTAssertTrue(c2.deviceList().contains { $0.kind == .tpm })
    }

    func testNewVMTemplateLinuxISO() throws {
        var spec = NewVMSpec(name: "test-vm", os: .defaultOS(in: .linux), firmware: .uefi,
                             memoryMiB: 2048, vcpus: 2, install: .iso("/iso/ubuntu.iso"),
                             diskPath: "/images/test.qcow2", networkSource: "host-bridge",
                             graphics: .spice)
        let xml = DomainTemplate.buildXML(spec, domainType: "kvm",
                                          emulator: "/usr/bin/qemu-system-x86_64", arch: "x86_64")
        let c = try DomainConfig(xml: xml)        // must be valid domain XML
        XCTAssertEqual(c.name, "test-vm")
        XCTAssertTrue(xml.contains("<domain type='kvm'>"))
        XCTAssertTrue(xml.contains("firmware='efi'"))
        // disk virtio + cdrom present, cdrom boots first
        let disks = c.deviceList().filter { $0.kind == .disk || $0.kind == .cdrom }
        XCTAssertEqual(disks.count, 2)
        XCTAssertTrue(c.deviceList().contains { $0.kind == .cdrom })
        XCTAssertTrue(xml.contains("bus='virtio'"))
        XCTAssertTrue(c.graphics?.kind == .spice)
        spec.memoryMiB = 4096
        XCTAssertTrue(DomainTemplate.buildXML(spec, domainType: "kvm",
            emulator: "x", arch: "x86_64").contains("\(4096 * 1024)"))
    }

    func testNewVMTemplateWindowsBIOSImport() throws {
        // Windows 10 — unlike Windows 11 it does not force UEFI, so BIOS sticks.
        let win10 = GuestOS.catalog.first { $0.id == "win10" }!
        let spec = NewVMSpec(name: "win", os: win10, firmware: .bios,
                             memoryMiB: 4096, vcpus: 4, install: .importDisk,
                             diskPath: "/images/win.qcow2", networkSource: "default",
                             graphics: .vnc)
        let xml = DomainTemplate.buildXML(spec, domainType: "kvm",
                                          emulator: "/usr/bin/qemu-system-x86_64", arch: "x86_64")
        let c = try DomainConfig(xml: xml)
        XCTAssertFalse(xml.contains("firmware='efi'"))       // BIOS
        XCTAssertTrue(xml.contains("bus='sata'"))            // Windows → sata
        XCTAssertTrue(xml.contains("offset='localtime'"))
        XCTAssertFalse(c.deviceList().contains { $0.kind == .cdrom })  // import → no CDROM
        XCTAssertEqual(c.graphics?.kind, .vnc)
    }

    func testHiddenControllersFilteredButPreserved() throws {
        let xml = """
        <domain type='kvm'><name>q35</name><devices>
          <controller type='pci' index='0' model='pcie-root'/>
          <controller type='pci' index='1' model='pcie-root-port'/>
          <controller type='pci' index='2' model='pcie-root-port'/>
          <controller type='pci' index='3' model='pcie-root-port'/>
          <controller type='usb' index='0' model='qemu-xhci'/>
          <controller type='sata' index='0'/>
          <interface type='network'><source network='default'/><model type='virtio'/></interface>
        </devices></domain>
        """
        let c = try DomainConfig(xml: xml)
        let controllers = c.deviceList().filter { $0.kind == .controller }
        // pcie-root + usb + sata shown; the 3 root ports hidden
        XCTAssertEqual(controllers.count, 3)
        XCTAssertTrue(controllers.contains { $0.title == "Controller PCIe 0" })
        XCTAssertTrue(controllers.contains { $0.title == "Controller USB 0" })
        XCTAssertTrue(controllers.contains { $0.title == "Controller SATA 0" })

        // NIC sorts before any controller (type-rank order).
        let kinds = c.deviceList().map(\.kind)
        XCTAssertLessThan(kinds.firstIndex(of: .interface)!, kinds.firstIndex(of: .controller)!)

        // A visible controller's positional id still resolves to the right element.
        let usb = try XCTUnwrap(controllers.first { $0.title.contains("USB") })
        XCTAssertEqual(usb.id, "controller-4")   // 5th controller in document order
        XCTAssertTrue(c.deviceXML(id: usb.id)?.contains("qemu-xhci") == true)

        // The hidden root ports remain in the serialized XML.
        let out = c.xmlString()
        XCTAssertEqual(out.components(separatedBy: "pcie-root-port").count - 1, 3)
        // The NIC after the controllers is still listed.
        XCTAssertTrue(c.deviceList().contains { $0.kind == .interface })
    }

    func testGeneralCPUBootAccessors() throws {
        var c = try DomainConfig(xml: sample)
        c.title = "My Server"
        c.desc = "web frontend"
        c.cpuMode = "host-passthrough"
        c.cpuModelName = "Skylake"
        c.cpuTopology = (sockets: 2, cores: 4, threads: 2)
        c.bootMenu = true

        let c2 = try DomainConfig(xml: c.xmlString())
        XCTAssertEqual(c2.title, "My Server")
        XCTAssertEqual(c2.desc, "web frontend")
        XCTAssertEqual(c2.cpuMode, "host-passthrough")
        XCTAssertEqual(c2.cpuModelName, "Skylake")
        XCTAssertEqual(c2.cpuTopology?.cores, 4)
        XCTAssertTrue(c2.bootMenu)

        // clear topology + boot menu
        c.cpuTopology = nil
        c.bootMenu = false
        let c3 = try DomainConfig(xml: c.xmlString())
        XCTAssertNil(c3.cpuTopology)
        XCTAssertFalse(c3.bootMenu)
    }

    func testReadOnlyHypervisorFields() throws {
        let spec = NewVMSpec(name: "vm", os: .defaultOS(in: .linux), firmware: .uefi,
                             memoryMiB: 2048, vcpus: 2, install: .none,
                             diskPath: "/d.qcow2", networkSource: "default", graphics: .spice)
        let xml = DomainTemplate.buildXML(spec, domainType: "kvm",
                                          emulator: "/usr/bin/qemu-system-x86_64", arch: "x86_64")
        let c = try DomainConfig(xml: xml)
        XCTAssertEqual(c.domainType, "kvm")
        XCTAssertEqual(c.arch, "x86_64")
        XCTAssertEqual(c.machine, "q35")
        XCTAssertEqual(c.emulator, "/usr/bin/qemu-system-x86_64")
        XCTAssertEqual(c.firmwareLabel, "UEFI")
    }

    func testNextTargetDev() throws {
        let c = try DomainConfig(xml: sample)   // already has vda
        XCTAssertEqual(c.nextTargetDev(bus: "virtio"), "vdb")
        XCTAssertEqual(c.nextTargetDev(bus: "sata"), "sda")
    }

    func testMemoryUnitConversion() throws {
        let xml = sample.replacingOccurrences(
            of: "<memory unit='KiB'>2097152</memory>",
            with: "<memory unit='MiB'>2048</memory>")
        let c = try DomainConfig(xml: xml)
        XCTAssertEqual(c.memoryKiB, 2_097_152)
    }
}

extension DomainConfigTests {
    /// The New VM wizard writes per-device <boot order='N'/>; the Boot panel
    /// writes os-level <boot dev='…'/>. libvirt rejects XML containing both,
    /// so the setter must strip the per-device form, and the getter must
    /// surface the per-device order when no os-level entries exist.
    func testBootDevicesBridgesPerDeviceBootOrder() throws {
        let wizardStyle = """
        <domain type='kvm'>
          <name>nv</name><uuid>11111111-2222-3333-4444-555555555556</uuid>
          <memory unit='KiB'>1048576</memory><vcpu>2</vcpu>
          <os><type arch='aarch64'>hvm</type></os>
          <devices>
            <disk type='file' device='disk'>
              <source file='/i/nv.qcow2'/><target dev='vda' bus='virtio'/>
              <boot order='2'/>
            </disk>
            <disk type='file' device='cdrom'>
              <source file='/i/nv.iso'/><target dev='sda' bus='sata'/>
              <boot order='1'/>
            </disk>
          </devices>
        </domain>
        """
        var cfg = try DomainConfig(xml: wizardStyle)
        XCTAssertEqual(cfg.bootDevices, ["cdrom", "hd"])

        cfg.bootDevices = ["hd", "cdrom"]
        let out = cfg.xmlString()
        XCTAssertFalse(out.contains("boot order"), "per-device boot must be stripped")
        XCTAssertTrue(out.contains("<boot dev=\"hd\""))
        XCTAssertEqual(cfg.bootDevices, ["hd", "cdrom"])
    }
}

extension DomainConfigTests {
    private var rulesXML: String { """
        <domain type='kvm'>
          <name>r</name><uuid>11111111-2222-3333-4444-555555555557</uuid>
          <memory unit='KiB'>1048576</memory><vcpu>2</vcpu>
          <os><type arch='aarch64'>hvm</type><boot dev='hd'/></os>
          <devices>
            <disk type='file' device='disk'>
              <source file='/i/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
            <disk type='file' device='cdrom'>
              <source file='/i/a.iso'/><target dev='sda' bus='sata'/>
            </disk>
            <controller type='sata' index='0'/>
            <controller type='usb' model='qemu-xhci'/>
            <interface type='network'><source network='default'/></interface>
            <graphics type='spice' autoport='yes'/>
            <video><model type='virtio'/></video>
            <input type='tablet' bus='usb'/>
            <sound model='ich9'/>
            <channel type='spicevmc'><target type='virtio' name='com.redhat.spice.0'/></channel>
            <memballoon model='virtio'/>
          </devices>
        </domain>
        """
    }

    func testRemovabilityRules() throws {
        let cfg = try DomainConfig(xml: rulesXML)
        let devices = cfg.deviceList()
        func dev(_ id: String) -> Device { devices.first { $0.id == id }! }

        // SATA controller has the CDROM attached → blocked.
        XCTAssertTrue(dev("controller-0").removability.isBlocked)
        // USB controller has the tablet attached → blocked.
        XCTAssertTrue(dev("controller-1").removability.isBlocked)
        // Only data disk → boot warning, still removable.
        if case .warning = dev("disk-0").removability {} else {
            XCTFail("boot disk should warn, got \(dev("disk-0").removability)")
        }
        XCTAssertTrue(dev("disk-0").removable)
        // Only graphics → warning. Only NIC → warning. Sound → ok.
        if case .warning = dev("graphics-0").removability {} else { XCTFail("graphics") }
        if case .warning = dev("interface-0").removability {} else { XCTFail("nic") }
        XCTAssertEqual(dev("sound-0").removability, .ok)
    }

    func testAddRules() throws {
        let cfg = try DomainConfig(xml: rulesXML)
        // memballoon present (hidden from the list but in the XML) → blocked.
        XCTAssertNotNil(cfg.addBlockReason(for: .memballoon))
        // No TPM/watchdog yet → allowed.
        XCTAssertNil(cfg.addBlockReason(for: .tpm))
        XCTAssertNil(cfg.addBlockReason(for: .watchdog))
        // SPICE present → spicevmc devices allowed; duplicates detectable.
        XCTAssertNil(cfg.addBlockReason(for: .smartcard))
        XCTAssertTrue(cfg.graphicsTypes.contains("spice"))
        XCTAssertTrue(cfg.channelTargetNames.contains("com.redhat.spice.0"))
        XCTAssertTrue(cfg.inputPairs.contains("tablet/usb"))

        // Without SPICE graphics, spicevmc devices are gated.
        let noSpice = rulesXML.replacingOccurrences(
            of: "<graphics type='spice' autoport='yes'/>",
            with: "<graphics type='vnc' autoport='yes'/>")
        let cfg2 = try DomainConfig(xml: noSpice)
        XCTAssertNotNil(cfg2.addBlockReason(for: .smartcard))
    }
}

extension DomainConfigTests {
    func testCloneXMLTransform() throws {
        let xml = """
        <domain type='kvm'>
          <name>orig</name><uuid>aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee</uuid>
          <memory unit='KiB'>1048576</memory><vcpu>2</vcpu>
          <os><type arch='aarch64'>hvm</type>
            <nvram>/var/lib/libvirt/qemu/nvram/orig_VARS.fd</nvram>
          </os>
          <devices>
            <disk type='file' device='disk'>
              <source file='/i/orig.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
            <disk type='file' device='cdrom'>
              <source file='/i/installer.iso'/><target dev='sda' bus='sata'/>
            </disk>
            <interface type='network'>
              <source network='default'/><mac address='52:54:00:11:22:33'/>
            </interface>
          </devices>
        </domain>
        """
        let cfg = try DomainConfig(xml: xml)
        let out = cfg.xmlForClone(newName: "copy",
                                  diskPathMap: ["/i/orig.qcow2": "/i/copy.qcow2",
                                                "/i/installer.iso": ""])  // skip ISO
        XCTAssertTrue(out.contains("<name>copy</name>"))
        XCTAssertFalse(out.contains("aaaaaaaa-bbbb"), "fresh UUID expected")
        XCTAssertFalse(out.contains("52:54:00:11:22:33"), "MACs must be stripped")
        XCTAssertFalse(out.contains("nvram"), "per-VM NVRAM must be dropped")
        XCTAssertTrue(out.contains("/i/copy.qcow2"))
        XCTAssertFalse(out.contains("/i/installer.iso"), "skipped disk keeps no source")
        // The original document is untouched.
        XCTAssertTrue(cfg.xmlString().contains("<name>orig</name>"))
    }

    func testDomainConfigDiffDetectsDeviceAndMemoryChanges() throws {
        let saved = """
        <domain type='kvm'>
          <name>vm</name><memory unit='KiB'>2097152</memory><vcpu>2</vcpu>
          <os><type arch='x86_64'>hvm</type><boot dev='hd'/></os>
          <devices>
            <disk type='file' device='disk'>
              <source file='/v/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
          </devices>
        </domain>
        """
        let live = """
        <domain type='kvm'>
          <name>vm</name><memory unit='KiB'>4194304</memory><vcpu>4</vcpu>
          <currentMemory unit='KiB'>4194304</currentMemory>
          <os><type arch='x86_64'>hvm</type><boot dev='hd'/></os>
          <devices>
            <disk type='file' device='disk'>
              <source file='/v/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
            <interface type='network'>
              <source network='default'/><model type='virtio'/>
            </interface>
          </devices>
        </domain>
        """
        let changes = try DomainConfigDiff.changes(liveXML: live, savedXML: saved)
        XCTAssertTrue(changes.contains { $0.label == "vCPUs" })
        XCTAssertTrue(changes.contains { $0.label == "Maximum memory" })
        XCTAssertTrue(changes.contains { $0.label == "Device" && $0.liveValue.contains("NIC") })
    }

    func testGraphicsGlEnabledAndDisable() throws {
        let withGl = """
        <domain type='kvm'>
          <name>vm</name>
          <devices>
            <graphics type='spice' port='5900' autoport='no'>
              <gl enable='yes'/>
            </graphics>
          </devices>
        </domain>
        """
        let cfg = try DomainConfig(xml: withGl)
        XCTAssertTrue(cfg.graphics?.glEnabled == true)
        let out = try XCTUnwrap(cfg.xmlDisablingGraphicsGl())
        XCTAssertTrue(out.contains("enable='no'") || out.contains("enable=\"no\""))
        let cfg2 = try DomainConfig(xml: out)
        XCTAssertFalse(cfg2.graphics?.glEnabled ?? true)
    }

    func testChipsetSwitchResetsPCITopology() throws {
        let q35 = """
        <domain type='kvm'>
          <name>vm</name>
          <os><type arch='x86_64' machine='pc-q35-noble'>hvm</type></os>
          <devices>
            <controller type='pci' model='pcie-root'/>
            <controller type='usb' model='qemu-xhci'>
              <address type='pci' domain='0x0000' bus='0x02' slot='0x00' function='0x0'/>
            </controller>
            <disk type='file' device='disk'>
              <source file='/img/vm.qcow2'/><target dev='vda' bus='virtio'/>
              <address type='pci' domain='0x0000' bus='0x04' slot='0x00' function='0x0'/>
            </disk>
          </devices>
        </domain>
        """
        let cfg = try DomainConfig(xml: q35)
        XCTAssertTrue(cfg.chipsetIsQ35)

        // No-op when the family is unchanged: addresses and machine are preserved.
        cfg.setChipset(q35: true)
        XCTAssertEqual(cfg.machine, "pc-q35-noble")
        XCTAssertTrue(cfg.xmlString().contains("bus='0x04'") || cfg.xmlString().contains("bus=\"0x04\""))

        // Switching family writes the alias, drops PCI controllers, strips addresses.
        cfg.setChipset(q35: false)
        let out = cfg.xmlString()
        XCTAssertFalse(cfg.chipsetIsQ35)
        XCTAssertTrue(out.contains("machine='pc'") || out.contains("machine=\"pc\""))
        XCTAssertFalse(out.contains("pcie-root"))         // PCI controllers removed
        XCTAssertFalse(out.contains("type='pci' domain"))  // device addresses stripped
        XCTAssertFalse(out.contains("type=\"pci\" domain"))
        XCTAssertTrue(out.contains("qemu-xhci"))           // non-PCI controllers kept
        XCTAssertTrue(out.contains("vda"))                 // disk itself kept
    }

    func testFirmwareToggleAndInstallGate() throws {
        let bios = """
        <domain type='kvm'>
          <name>vm</name>
          <os><type arch='x86_64' machine='q35'>hvm</type></os>
          <devices>
            <disk type='file' device='cdrom'>
              <source file='/iso/install.iso'/><target dev='sda' bus='sata'/>
            </disk>
          </devices>
        </domain>
        """
        let cfg = try DomainConfig(xml: bios)
        XCTAssertEqual(cfg.firmwareLabel, "BIOS")
        XCTAssertFalse(cfg.firmwareIsEFI)
        XCTAssertFalse(cfg.hasInstalledDisk)   // only a CD-ROM attached

        cfg.setFirmware(efi: true)
        XCTAssertTrue(cfg.firmwareIsEFI)
        XCTAssertEqual(cfg.firmwareLabel, "UEFI")
        let efiOut = cfg.xmlString()
        XCTAssertTrue(efiOut.contains("firmware='efi'") || efiOut.contains("firmware=\"efi\""))

        cfg.setFirmware(efi: false)
        XCTAssertFalse(cfg.firmwareIsEFI)
        XCTAssertFalse(cfg.xmlString().contains("firmware="))

        // An OS disk with a source flips the install gate.
        let installed = try DomainConfig(xml: bios.replacingOccurrences(of: "device='cdrom'", with: "device='disk'"))
        XCTAssertTrue(installed.hasInstalledDisk)
    }

    func testFirmwareEFIToBIOSClearsAutoselectionBlock() throws {
        // A libvirt-autoselected UEFI guest: firmware='efi' attribute plus a
        // <firmware> feature block, loader and nvram. Switching to BIOS must remove
        // all of them, else define fails with "cannot use feature-based firmware
        // autoselection when firmware autoselection is disabled".
        let uefi = """
        <domain type='kvm'>
          <name>vm</name>
          <os firmware='efi'>
            <type arch='x86_64' machine='pc-q35-noble'>hvm</type>
            <firmware>
              <feature enabled='no' name='enrolled-keys'/>
              <feature enabled='yes' name='secure-boot'/>
            </firmware>
            <loader readonly='yes' secure='yes' type='pflash'>/usr/share/OVMF/OVMF_CODE.secboot.fd</loader>
            <nvram template='/usr/share/OVMF/OVMF_VARS.fd'>/var/lib/libvirt/qemu/nvram/vm_VARS.fd</nvram>
            <boot dev='hd'/>
          </os>
        </domain>
        """
        let cfg = try DomainConfig(xml: uefi)
        XCTAssertTrue(cfg.firmwareIsEFI)

        cfg.setFirmware(efi: false)
        let out = cfg.xmlString()
        XCTAssertFalse(cfg.firmwareIsEFI)
        XCTAssertFalse(out.contains("firmware="))   // attribute gone
        XCTAssertFalse(out.contains("<firmware"))    // feature block gone
        XCTAssertFalse(out.contains("<loader"))
        XCTAssertFalse(out.contains("<nvram"))
        XCTAssertTrue(out.contains("boot dev='hd'") || out.contains("boot dev=\"hd\""))
    }

    func testSpiceGlLocalOnlyErrorDetection() {
        // The exact failure QEMU/libvirt reports for gl=yes + -spice port/tls-port.
        let real = "internal error: process exited while connecting to monitor: "
            + "2026-06-19T05:48:31Z qemu-system-x86_64: SPICE GL support is local-only "
            + "for now and incompatible with -spice port/tls-port"
        XCTAssertTrue(DomainConfig.isSpiceGlLocalOnlyError(real))
        // Unrelated start failures must not trigger the GL recovery path.
        XCTAssertFalse(DomainConfig.isSpiceGlLocalOnlyError(
            "internal error: process exited while connecting to monitor: "
            + "qemu-system-x86_64: could not open disk image: Permission denied"))
        XCTAssertFalse(DomainConfig.isSpiceGlLocalOnlyError("Cannot access storage file"))
    }

    func testDeviceXMLBySignatureKeysMatchDiffSignatures() throws {
        let c = try DomainConfig(xml: sample)
        XCTAssertEqual(c.deviceDiffSignatures(), Set(c.deviceXMLBySignature().keys))
    }

    func testDeviceXMLBySignatureProvidesRevertFragments() throws {
        let saved = """
        <domain type='kvm'>
          <name>vm</name><vcpu>2</vcpu>
          <devices>
            <disk type='file' device='disk'>
              <source file='/v/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
          </devices>
        </domain>
        """
        let live = """
        <domain type='kvm'>
          <name>vm</name><vcpu>4</vcpu>
          <devices>
            <disk type='file' device='disk'>
              <source file='/v/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
            <interface type='network'>
              <source network='default'/><model type='virtio'/>
            </interface>
          </devices>
        </domain>
        """
        let liveCfg = try DomainConfig(xml: live)
        let savedCfg = try DomainConfig(xml: saved)
        let liveMap = liveCfg.deviceXMLBySignature()
        let savedMap = savedCfg.deviceXMLBySignature()

        let detachSigs = Set(liveMap.keys).subtracting(savedMap.keys).sorted()
        XCTAssertEqual(detachSigs.count, 1)
        XCTAssertTrue(detachSigs[0].contains("NIC"))
        let detachXML = try XCTUnwrap(liveMap[detachSigs[0]])
        XCTAssertTrue(detachXML.contains("<interface"))
        XCTAssertTrue(detachXML.contains("default"))

        let attachSigs = Set(savedMap.keys).subtracting(liveMap.keys).sorted()
        XCTAssertTrue(attachSigs.isEmpty)

        let savedOnly = """
        <domain type='kvm'>
          <name>vm</name><vcpu>2</vcpu>
          <devices>
            <disk type='file' device='disk'>
              <source file='/v/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
            <interface type='network'>
              <source network='default'/><model type='virtio'/>
            </interface>
          </devices>
        </domain>
        """
        let liveOnlyDisk = """
        <domain type='kvm'>
          <name>vm</name><vcpu>2</vcpu>
          <devices>
            <disk type='file' device='disk'>
              <source file='/v/a.qcow2'/><target dev='vda' bus='virtio'/>
            </disk>
          </devices>
        </domain>
        """
        let savedMap2 = try DomainConfig(xml: savedOnly).deviceXMLBySignature()
        let liveMap2 = try DomainConfig(xml: liveOnlyDisk).deviceXMLBySignature()
        let attachSigs2 = Set(savedMap2.keys).subtracting(liveMap2.keys).sorted()
        XCTAssertEqual(attachSigs2.count, 1)
        XCTAssertTrue(attachSigs2[0].contains("NIC"))
        let attachXML = try XCTUnwrap(savedMap2[attachSigs2[0]])
        XCTAssertTrue(attachXML.contains("<interface"))
    }

    func testGuestOSCatalogIncludesCurrentReleases() {
        let ids = Set(GuestOS.catalog.map(\.id))
        XCTAssertTrue(ids.contains("ubuntu26.04"))
        XCTAssertTrue(ids.contains("fedora44"))
        XCTAssertTrue(ids.contains("rhel10"))
        XCTAssertTrue(ids.contains("opensuse16"))
        XCTAssertTrue(ids.contains("freebsd151"))
        XCTAssertFalse(ids.contains("fedora42"), "retired profiles should be removed")
    }

    func testCdromSourceInsertedBeforeTarget() throws {
        let xml = """
        <domain type='kvm'><name>vm</name><devices>
          <disk type='file' device='cdrom'>
            <driver name='qemu' type='raw'/>
            <backingStore/>
            <target dev='sda' bus='sata'/>
            <readonly/>
          </disk>
        </devices></domain>
        """
        var cfg = try DomainConfig(xml: xml)
        let id = try XCTUnwrap(cfg.deviceList().first { $0.kind == .cdrom }?.id)
        cfg.setDiskSource(deviceID: id, path: "/images/install.iso")
        let out = cfg.xmlString()
        XCTAssertTrue(out.contains("install.iso"))
        let driver = out.range(of: "<driver")
        let source = out.range(of: "<source")
        let target = out.range(of: "<target")
        XCTAssertNotNil(driver); XCTAssertNotNil(source); XCTAssertNotNil(target)
        XCTAssertLessThan(driver!.lowerBound, source!.lowerBound)
        XCTAssertLessThan(source!.lowerBound, target!.lowerBound)
    }

    func testCdromUpdateXMLIsMinimal() throws {
        let xml = """
        <domain type='kvm'><name>vm</name><devices>
          <disk type='file' device='cdrom'>
            <driver name='qemu' type='raw'/>
            <source file='/images/install.iso'/>
            <target dev='sda' bus='sata'/>
            <readonly/>
            <boot order='1'/>
            <address type='drive' controller='0' bus='0' target='0' unit='0'/>
          </disk>
        </devices></domain>
        """
        let cfg = try DomainConfig(xml: xml)
        let id = try XCTUnwrap(cfg.deviceList().first { $0.kind == .cdrom }?.id)
        let frag = try XCTUnwrap(cfg.cdromUpdateXML(deviceID: id))
        XCTAssertTrue(frag.contains("/images/install.iso"))
        XCTAssertTrue(frag.contains("<readonly/>"))
        XCTAssertFalse(frag.contains("boot order"))
        XCTAssertFalse(frag.contains("<address"))
    }
}

// MARK: - XML correctness fixes (editor round-trips libvirt would reject)

extension DomainConfigTests {
    private var vmXML: String { """
        <domain type='kvm'>
          <name>vm1</name><uuid>11111111-2222-3333-4444-555555555555</uuid>
          <memory unit='KiB'>4194304</memory>
          <vcpu placement='static' current='2'>4</vcpu>
          <sysinfo type='smbios'><system><entry name='uuid'>11111111-2222-3333-4444-555555555555</entry></system></sysinfo>
          <os firmware='efi'><type arch='x86_64' machine='pc-q35-8.2'>hvm</type>
            <loader readonly='yes' secure='yes' type='pflash'>/usr/share/OVMF/OVMF_CODE_4M.secboot.fd</loader>
            <nvram>/var/lib/libvirt/qemu/nvram/vm1_VARS.fd</nvram></os>
          <cpu mode='host-passthrough' check='none' migratable='on'>
            <topology sockets='1' dies='1' cores='4' threads='1'/>
          </cpu>
          <devices>
            <disk type='block' device='disk'>
              <driver name='qemu' type='raw'/><source dev='/dev/vg0/vm1'/>
              <target dev='vda' bus='virtio'/>
              <address type='pci' domain='0x0000' bus='0x04' slot='0x00' function='0x0'/>
            </disk>
            <disk type='volume' device='disk'>
              <driver name='qemu' type='qcow2'/><source pool='default' volume='data.qcow2'/>
              <target dev='vdb' bus='virtio'/><shareable/>
            </disk>
            <disk type='file' device='cdrom'>
              <driver name='qemu' type='raw'/><source file='/isos/x.iso'/>
              <target dev='sda' bus='sata'/><readonly/>
              <address type='drive' controller='0' bus='0' target='0' unit='0'/>
            </disk>
            <disk type='file' device='disk'>
              <driver name='qemu' type='qcow2'/><source file='/img/scratch.qcow2'/>
              <target dev='vdc' bus='virtio'/>
            </disk>
            <interface type='network'><mac address='52:54:00:00:00:01'/><source network='default'/><model type='virtio'/></interface>
            <interface type='network'><mac address='52:54:00:00:00:02'/><source network='default'/><model type='virtio'/></interface>
            <graphics type='vnc' port='-1' autoport='yes' listen='127.0.0.1' passwd='s3cret'>
              <listen type='address' address='127.0.0.1'/>
            </graphics>
            <video><model type='qxl' ram='65536' vram='65536' vgamem='16384' heads='1' primary='yes'/></video>
          </devices>
        </domain>
        """
    }

    func testVcpuSetterDropsCurrentAndKeepsTopologyConsistent() throws {
        var c = try DomainConfig(xml: vmXML)
        XCTAssertEqual(c.vcpu, 4)
        XCTAssertEqual(c.vcpuCurrent, 2)

        c.vcpu = 6   // 1 socket × 1 die × 1 thread → 6 cores
        var c2 = try DomainConfig(xml: c.xmlString())
        XCTAssertEqual(c2.vcpu, 6)
        XCTAssertEqual(c2.vcpuCurrent, 6, "stale current='2' must not survive")
        XCTAssertEqual(c2.cpuTopology?.cores, 6)

        // Not divisible by sockets × threads → collapse to 1 socket of N cores.
        c2.cpuTopology = (sockets: 2, cores: 2, threads: 2)
        c2.vcpu = 3
        let t = try XCTUnwrap(c2.cpuTopology)
        XCTAssertEqual(t.sockets * t.cores * t.threads, 3)
        XCTAssertFalse(c2.xmlString().contains("dies=\"2\""))
    }

    func testCpuModeSwitchDropsAttributesLibvirtRejects() throws {
        var c = try DomainConfig(xml: vmXML)
        c.cpuMode = "host-model"
        let out = c.xmlString()
        XCTAssertFalse(out.contains("migratable"), "migratable is only valid for host-passthrough/maximum")
        XCTAssertTrue(out.contains("<topology"), "topology survives a mode change")

        c.cpuMode = "custom"
        c.cpuModelName = "Skylake-Client"
        c.cpuMode = "host-passthrough"
        XCTAssertEqual(c.cpuModelName, "", "a named model belongs to custom mode only")
    }

    func testDiskBusChangeDropsAddressAndRetargets() throws {
        let c = try DomainConfig(xml: vmXML)
        c.setField(deviceID: "disk-0", .childAttr(child: "target", attr: "bus"), string: "sata")
        let frag = try XCTUnwrap(c.deviceXML(id: "disk-0"))
        XCTAssertFalse(frag.contains("<address"), "a PCI address is invalid on SATA")
        XCTAssertEqual(c.disk(id: "disk-0")?.bus, "sata")
        XCTAssertEqual(c.disk(id: "disk-0")?.target, "sdb", "sda is the CD-ROM; vd* doesn't fit SATA")

        // Same prefix family keeps the target name.
        c.setField(deviceID: "disk-2", .childAttr(child: "target", attr: "bus"), string: "scsi")
        XCTAssertEqual(c.disk(id: "disk-2")?.target, "sda")
        XCTAssertFalse(c.deviceXML(id: "disk-2")!.contains("<address"))
    }

    func testNextTargetDevPrefixesAndOverflow() throws {
        let c = try DomainConfig(xml: vmXML)
        XCTAssertEqual(c.nextTargetDev(bus: "virtio"), "vdd")
        XCTAssertEqual(c.nextTargetDev(bus: "sata"), "sdb")
        XCTAssertEqual(c.nextTargetDev(bus: "usb"), "sdb")
        XCTAssertEqual(c.nextTargetDev(bus: "ide"), "hda")
        XCTAssertEqual(DomainConfig.diskSuffix(0), "a")
        XCTAssertEqual(DomainConfig.diskSuffix(25), "z")
        XCTAssertEqual(DomainConfig.diskSuffix(26), "aa")
        XCTAssertEqual(DomainConfig.diskSuffix(27), "ab")
        XCTAssertEqual(DomainConfig.diskSuffix(26 + 26 * 26), "aaa")

        var many = "<domain type='kvm'><name>m</name><devices>"
        for i in 0..<26 {
            many += "<disk type='file' device='disk'><target dev='vd\(DomainConfig.diskSuffix(i))' bus='virtio'/></disk>"
        }
        many += "</devices></domain>"
        XCTAssertEqual(try DomainConfig(xml: many).nextTargetDev(bus: "virtio"), "vdaa")
    }

    func testGraphicsListenKeepsListenChildInSync() throws {
        let c = try DomainConfig(xml: vmXML)
        let id = try XCTUnwrap(c.deviceList().first { $0.kind == .graphics }?.id)
        c.setField(deviceID: id, .attr("listen"), string: "0.0.0.0")
        var frag = try XCTUnwrap(c.deviceXML(id: id))
        XCTAssertTrue(frag.contains("listen=\"0.0.0.0\""))
        XCTAssertTrue(frag.contains("address=\"0.0.0.0\""))
        XCTAssertFalse(frag.contains("127.0.0.1"), "attribute and <listen> must agree")
        XCTAssertTrue(frag.contains("passwd=\"s3cret\""), "unrelated attributes survive")

        c.setField(deviceID: id, .attr("listen"), string: nil)   // hypervisor default
        frag = try XCTUnwrap(c.deviceXML(id: id))
        XCTAssertFalse(frag.contains("listen="))
        XCTAssertFalse(frag.contains("<listen"))
    }

    func testVideoModelChangeDropsQxlOnlyAttributes() throws {
        let c = try DomainConfig(xml: vmXML)
        c.setField(deviceID: "video-0", .childAttr(child: "model", attr: "type"), string: "virtio")
        let frag = try XCTUnwrap(c.deviceXML(id: "video-0"))
        XCTAssertTrue(frag.contains("type=\"virtio\""))
        for a in ["ram=", "vram=", "vgamem="] { XCTAssertFalse(frag.contains(a), a) }
        XCTAssertTrue(frag.contains("primary=\"yes\""))
    }

    func testDiskInfoExposesPoolSharingAndTargets() throws {
        let c = try DomainConfig(xml: vmXML)
        let d = c.disks
        XCTAssertEqual(d[0].sourceKey, "/dev/vg0/vm1")
        XCTAssertEqual(d[1].pool, "default")
        XCTAssertEqual(d[1].sourceKey, "default/data.qcow2")
        XCTAssertTrue(d[1].shareable)
        XCTAssertTrue(d[2].readOnly)
        XCTAssertNil(c.disk(id: "disk-1")?.source, "a volume name is not a path")
        XCTAssertEqual(c.diskDeviceID(forTarget: "sda"), "disk-2")
        XCTAssertNil(c.diskDeviceID(forTarget: "sdz"))
    }

    func testCloneRemapsBlockAndVolumeDisksAndSysinfo() throws {
        let c = try DomainConfig(xml: vmXML)
        let out = c.xmlForClone(newName: "vm2", diskPathMap: [
            "/dev/vg0/vm1": "/dev/vg0/vm1-vm2",
            "default/data.qcow2": "/var/lib/libvirt/images/data-vm2.qcow2",
            "/isos/x.iso": "",                 // skipped CD-ROM → empty drive
            "/img/scratch.qcow2": "",          // skipped disk → detached
        ])
        let clone = try DomainConfig(xml: out)
        XCTAssertEqual(clone.name, "vm2")
        XCTAssertFalse(out.contains("/dev/vg0/vm1\""), "block disk must not point at the original LV")
        XCTAssertTrue(out.contains("dev=\"/dev/vg0/vm1-vm2\""))
        XCTAssertFalse(out.contains("data.qcow2\""), "pool volume must not be shared")
        XCTAssertTrue(out.contains("file=\"/var/lib/libvirt/images/data-vm2.qcow2\""))
        XCTAssertFalse(out.contains("scratch.qcow2"))
        XCTAssertEqual(clone.disks.count, 3)
        XCTAssertEqual(clone.disks.first { $0.device == "cdrom" }?.source, nil)
        // SMBIOS uuid follows the new <uuid>.
        XCTAssertFalse(out.contains("11111111-2222-3333-4444-555555555555"))
        XCTAssertFalse(out.contains("nvram"))
        XCTAssertFalse(out.contains("52:54:00:00:00:01"))
    }

    func testSetDiskSourcePicksBlockTypeAndVolumeFormat() throws {
        let c = try DomainConfig(xml: vmXML)
        c.setDiskSource(deviceID: "disk-3", path: "/dev/vg0/new", format: nil)
        var frag = try XCTUnwrap(c.deviceXML(id: "disk-3"))
        XCTAssertTrue(frag.contains("type=\"block\""))
        XCTAssertTrue(frag.contains("dev=\"/dev/vg0/new\""))
        XCTAssertTrue(frag.contains("type=\"raw\""), "block devices are raw")

        c.setDiskSource(deviceID: "disk-3", path: "/img/b.img", format: "qcow2")
        frag = try XCTUnwrap(c.deviceXML(id: "disk-3"))
        XCTAssertTrue(frag.contains("type=\"file\""))
        XCTAssertTrue(frag.contains("file=\"/img/b.img\""))
        XCTAssertTrue(frag.contains("type=\"qcow2\""))

        XCTAssertEqual(DeviceBuilder.imageFormat(volumeFormat: "raw", path: "/a.qcow2"), "raw")
        XCTAssertEqual(DeviceBuilder.imageFormat(volumeFormat: "iso", path: "/a.iso"), nil)
        XCTAssertTrue(DeviceBuilder.disk(path: "/dev/sdb", format: "raw", bus: "virtio",
                                         target: "vdb", readOnly: false).contains("<source dev='/dev/sdb'/>"))
    }

    func testVirtiofsAddsSharedMemoryBackingAndEscapes() throws {
        let c = try DomainConfig(xml: vmXML)
        try c.appendDeviceXML(DeviceBuilder.filesystem(source: "/srv/a'b&c", target: "tag"))
        let out = c.xmlString()
        XCTAssertTrue(out.contains("<memoryBacking>"))
        XCTAssertTrue(out.contains("type=\"memfd\""))
        XCTAssertTrue(out.contains("mode=\"shared\""))
        XCTAssertTrue(out.contains("/srv/a'b&amp;c") || out.contains("/srv/a&apos;b&amp;c"))
        // Idempotent: a second share doesn't duplicate the backing.
        try c.appendDeviceXML(DeviceBuilder.filesystem(source: "/srv/x", target: "x"))
        XCTAssertEqual(c.xmlString().components(separatedBy: "<memoryBacking>").count - 1, 1)
    }

    func testFirmwareReselectIsNoOp() throws {
        let c = try DomainConfig(xml: vmXML)
        c.setFirmware(efi: true)
        XCTAssertTrue(c.xmlString().contains("OVMF_CODE_4M.secboot.fd"), "explicit loader kept")
    }

    func testDiffSignaturesKeepIdenticalNICsDistinctAndCompareCurrentVcpus() throws {
        let c = try DomainConfig(xml: vmXML)
        let nics = c.deviceDiffSignatures().filter { $0.hasPrefix("NIC") }
        XCTAssertEqual(nics.count, 2)

        let saved = vmXML
        let live = vmXML.replacingOccurrences(of: "current='2'>4<", with: "current='3'>4<")
        let changes = try DomainConfigDiff.changes(liveXML: live, savedXML: saved)
        let v = try XCTUnwrap(changes.first { $0.label == "vCPUs" })
        XCTAssertEqual(v.liveValue, "3")
        XCTAssertEqual(v.savedValue, "2")
    }

    func testNewVMTemplateTopologyFormatAndDisplayDevices() throws {
        let win11 = GuestOS.catalog.first { $0.id == "win11" }!
        let spec = NewVMSpec(name: "w", os: win11, firmware: .uefi, memoryMiB: 8192, vcpus: 4,
                             install: .importDisk, diskPath: "/dev/vg0/w", diskFormat: "raw",
                             networkSource: "default", graphics: .vnc)
        let xml = DomainTemplate.buildXML(spec, domainType: "kvm", emulator: "/e", arch: "x86_64")
        let c = try DomainConfig(xml: xml)
        XCTAssertEqual(c.cpuTopology?.sockets, 1)
        XCTAssertEqual(c.cpuTopology?.cores, 4)
        XCTAssertEqual(c.cpuMode, "host-passthrough")
        XCTAssertTrue(xml.contains("<disk type='block' device='disk'>"))
        XCTAssertTrue(xml.contains("<source dev='/dev/vg0/w'/>"))
        XCTAssertTrue(xml.contains("type='raw' discard='unmap'"))
        XCTAssertFalse(xml.contains("spicevmc"), "no SPICE agent channel on a VNC display")
        XCTAssertTrue(xml.contains("<stats period='5'/>"))

        var spice = spec
        spice.graphics = .spice
        XCTAssertTrue(DomainTemplate.buildXML(spice, domainType: "kvm", emulator: "/e", arch: "x86_64")
            .contains("com.redhat.spice.0"))
        // Without KVM, host-passthrough can't start; keep the default CPU model.
        let tcg = try DomainConfig(xml: DomainTemplate.buildXML(spec, domainType: "qemu",
                                                                emulator: "/e", arch: "x86_64"))
        XCTAssertEqual(tcg.cpuMode, "")
        XCTAssertEqual(tcg.cpuTopology?.cores, 4)
    }
}
