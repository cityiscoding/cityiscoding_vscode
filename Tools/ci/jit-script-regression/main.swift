import Foundation

// Prints what Sources/Services/StikDebugJITScript.swift produces, for test.mjs:
//   jit-script source <qemu|attach-only> <report hex> <pid>   the script StikDebug / StosDebug would run
//   jit-script report <raw hex>                               how the app logs a report the script wrote

// Stand-ins for the brk calls of Sources/Bridge/a3012_jit.c (only the script text and the report are tested here).
func a3012_jit26_send_script(_ script: UnsafePointer<CChar>?, _ len: Int) -> UInt64 { 0 }
func a3012_jit26_detach() {}
func a3012_jit_traced() -> Int32 { 1 }

let arguments = CommandLine.arguments
func hex(_ text: String) -> UInt64 { UInt64(text, radix: 16) ?? 0 }

switch arguments.count > 1 ? arguments[1] : "" {
case "source" where arguments.count == 5 && ["qemu", "attach-only"].contains(arguments[2]):
    print(StikDebugJITScript.source(mode: arguments[2] == "qemu" ? .serveQEMU : .attachOnly,
                                    reportAddress: hex(arguments[3]), pid: Int32(arguments[4]) ?? 0), terminator: "")
case "report" where arguments.count == 3:
    print(StikDebugJITScript.Report(raw: hex(arguments[2]))?.summary ?? "nil")
default:
    FileHandle.standardError.write(Data("usage: jit-script source <qemu|attach-only> <report> <pid> | report <raw>\n".utf8))
    exit(2)
}
