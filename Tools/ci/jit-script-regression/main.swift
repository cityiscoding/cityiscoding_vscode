import Foundation

// Prints what Sources/Services/StikDebugJITScript.swift produces, for test.mjs:
//   jit-script source <marker hex> <report hex> <nonce hex> <pid>   the script StikDebug / StosDebug would run
//   jit-script report <raw hex>                                      how the app logs a report the script wrote

// Stand-ins for the brk calls of Sources/Bridge/a3012_jit.c (only the script text and the report are tested here).
func a3012_jit26_send_script(_ script: UnsafePointer<CChar>?, _ len: Int) -> UInt64 { 0 }
func a3012_jit26_detach() {}

let arguments = CommandLine.arguments
func hex(_ text: String) -> UInt64 { UInt64(text, radix: 16) ?? 0 }

switch arguments.count > 1 ? arguments[1] : "" {
case "source" where arguments.count == 6:
    print(StikDebugJITScript.source(markerAddress: hex(arguments[2]), reportAddress: hex(arguments[3]),
                                    nonce: hex(arguments[4]), pid: Int32(arguments[5]) ?? 0), terminator: "")
case "report" where arguments.count == 3:
    print(StikDebugJITScript.Report(raw: hex(arguments[2]))?.summary ?? "nil")
default:
    FileHandle.standardError.write(Data("usage: jit-script source <marker> <report> <nonce> <pid> | report <raw>\n".utf8))
    exit(2)
}
