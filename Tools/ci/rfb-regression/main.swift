import Foundation
let client = RFBClient()
let done = DispatchSemaphore(value: 0)
client.onUpdate = {
    let shot = client.snapshot()
    print("FRAME \(shot.width) \(shot.height) \(shot.data.map { String($0) }.joined(separator: ","))")
    fflush(stdout)
}
client.onDisconnect = { message in print("END \(message)"); fflush(stdout); done.signal() }
client.connect(unixPath: CommandLine.arguments[1], attempts: 1)
if done.wait(timeout: .now() + 5) == .timedOut { client.close(); exit(2) }
