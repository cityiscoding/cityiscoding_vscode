// Prints the guest scripts exactly as the app builds them, so the CI boot test runs the real text instead of a copy.
// Built with: swiftc Sources/Services/{GuestScripts,GuestToolScripts,LinuxDistroCatalog,ToolchainCatalog,GraphContext}.swift Tools/ci/scriptgen/main.swift
import Foundation

let args = Array(CommandLine.arguments.dropFirst())

func argument(_ index: Int, _ name: String) -> String {
    guard index < args.count else {
        FileHandle.standardError.write("missing \(name)\n".data(using: .utf8)!)
        exit(2)
    }
    return args[index]
}

switch args.first ?? "" {
case "hooks":
    print(GuestScripts.hooks(vmName: args.count > 1 ? args[1] : "Alpine"), terminator: "")
case "alpine-install":
    print(GuestScripts.alpineInstall(publicKey: argument(1, "public key")), terminator: "")
case "helper-install":
    // helper-install DISTRO-ID KEY: the script the Alpine ISO runs to write OpenWrt / Void onto the disk.
    print(GuestScripts.helperInstall(distroID: argument(1, "distro id"), publicKey: argument(2, "public key")), terminator: "")
case "cloud-user-data":
    let family: LinuxDistro.Family = (args.count > 2 && args[2] == "alpine") ? .alpine : .debian
    print(CloudSeed.userData(publicKey: argument(1, "public key"), family: family), terminator: "")
case "cloud-meta-data":
    print(CloudSeed.metaData(instanceID: argument(1, "instance id")), terminator: "")
case "ready-marker":
    print(CloudSeed.readyMarker, terminator: "")
case "toolchain-launch":
    // The detached install job the app starts for these packages (AlpineProvisioner → ToolchainJob).
    let system = ToolchainSystem(rawValue: argument(1, "system")) ?? .alpine
    let job = ToolchainJob.script(system: system, packages: Array(args.dropFirst(2)), lowPriority: false)
    print(ToolchainJob.launchScript(job: job), terminator: "")
case "graphify":
    // graphify PATH: install graphify if needed and build / update the graph of the project at PATH (ProjectMapService).
    print(GraphContext.vmScript(guestPath: argument(1, "guest path")), terminator: "")
case "graphify-install":
    // What the app runs on its own once a terminal VM is ready: install graphify if it is missing (ProjectMapService).
    print(GraphContext.installScript, terminator: "")
case "toolchain-poll":
    print(ToolchainJob.pollScript(offset: Int(argument(1, "offset")) ?? 0), terminator: "")
case "distro":
    // The catalog entry as KEY=value lines, so CI downloads exactly what the app offers.
    let distro = LinuxDistro.find(argument(1, "distro id"))
    print("""
    ID=\(distro.id)
    FAMILY=\(distro.family == .alpine ? "alpine" : "debian")
    BASE=\(distro.baseURL)
    FILE=\(distro.fileName)
    SUMS=\(distro.checksumFileName)
    PATTERN=\(distro.filePattern ?? "")
    SYSTEM=\(distro.family.rawValue)
    SELECTABLE=\(LinuxDistro.selectable.contains(distro) ? 1 : 0)
    """)
default:
    FileHandle.standardError.write("usage: scriptgen hooks [vm] | alpine-install KEY | cloud-user-data KEY [alpine|debian] | cloud-meta-data ID | ready-marker | helper-install ID KEY | toolchain-launch SYSTEM PKG... | toolchain-poll OFFSET\n".data(using: .utf8)!)
    exit(2)
}
