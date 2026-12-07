import SwiftUI

/// The JIT controls of the first terminal setup (VMSetupView), shared with Settings so the same choices can be
/// changed later: CPU mode, which app enables JIT (StikDebug / StosDebug / automatic), the script option, the state
/// and what the enabler last said. `applyCPUMode` adds Settings' "Apply" (it restarts a running VM); in the setup
/// screen the mode is used by the install that follows.
struct JITSettingsControls: View {
    @ObservedObject var preferences: EditorPreferences
    var applyCPUMode = false
    var busy = false
    @ObservedObject private var vms = VirtualMachineService.shared
    @ObservedObject private var jit = JITStatusService.shared

    var body: some View {
        Group {
            if vms.interpreterAvailable() {
                Picker(preferences.tr("Chế độ CPU máy ảo", "VM CPU mode"), selection: $vms.cpuMode) {
                    ForEach(VirtualMachineService.CPUMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .font(.system(size: 13))
                if applyCPUMode {
                    Button(preferences.tr("Áp dụng chế độ CPU", "Apply CPU mode")) {
                        Task { await vms.applyCPUMode(vms.cpuMode) }
                    }
                    .disabled(vms.switchingToJIT || busy)
                }
                Text(vms.cpuSummary).font(.system(size: 12)).foregroundColor(.secondary)
            }
            Toggle(preferences.tr("Giảm tốc máy ảo khi iPhone nóng", "Slow the VM down when the iPhone is hot"), isOn: $vms.thermalGovernor)
                .font(.system(size: 13))
            Text(vms.thermalDuty < 1
                 ? preferences.tr("iPhone đang nóng: máy ảo chạy \(Int(vms.thermalDuty * 100)) % thời gian để hạ nhiệt.",
                                  "The iPhone is hot: the VM runs \(Int(vms.thermalDuty * 100)) % of the time to cool down.")
                 : preferences.tr("Khi iPhone nóng (mức serious / critical), CPU máy ảo tạm dừng một phần mỗi giây.",
                                  "When the iPhone is hot (serious / critical), the VM's CPUs pause part of each second."))
                .font(.system(size: 12)).foregroundColor(.secondary)
            Label(jit.isEnabled ? preferences.tr("JIT đang bật", "JIT is on") : preferences.tr("JIT đang tắt", "JIT is off"),
                  systemImage: jit.isEnabled ? "bolt.fill" : "bolt.slash")
                .foregroundColor(jit.isEnabled ? .green : .orange)
            if jit.usesScript {
                Label(preferences.tr("iOS 26 (TXM): Cityiscoding tự mở StikDebug / StosDebug kèm script JIT riêng mỗi lần khởi động máy ảo, rồi debugger tự tách ra. Nếu bạn mở Cityiscoding từ StikDebug / StosDebug, Cityiscoding dùng luôn script đang gắn.",
                                     "iOS 26 (TXM): Cityiscoding opens StikDebug / StosDebug with its own JIT script for every VM start; the debugger detaches afterwards. If you launched Cityiscoding from StikDebug / StosDebug, Cityiscoding uses the script already attached."),
                      systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundColor(.secondary)
            }
            Picker(preferences.tr("Trình bật JIT", "JIT enabler"), selection: $jit.preferredEnabler) {
                ForEach(JITStatusService.Enabler.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .font(.system(size: 13))
            if jit.activeEnabler == nil {
                Text(preferences.tr("Chưa thấy StikDebug hay StosDebug trên máy.", "Neither StikDebug nor StosDebug is installed."))
                    .font(.system(size: 12)).foregroundColor(.orange)
            }
            // iOS 26 (TXM): once JIT is on, each VM start asks StikDebug / StosDebug by itself.
            if !jit.isEnabled {
                Button(preferences.tr("Bật JIT bằng \(jit.activeEnabler?.title ?? "StikDebug") ngay", "Enable JIT with \(jit.activeEnabler?.title ?? "StikDebug") now")) {
                    jit.requestForVirtualMachine()
                }
                .disabled(busy)
            }
            if !jit.detail.isEmpty {
                Text(jit.detail).font(.system(size: 12)).foregroundColor(.secondary)
            }
            if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26 {
                Toggle(preferences.tr("Luôn gửi script JIT cho StikDebug", "Always send the JIT script to StikDebug"), isOn: $jit.forceScript)
                    .font(.system(size: 13))
            }
        }
    }

    /// The setup screen's explanation of JIT and the interpreter.
    static func footer(_ preferences: EditorPreferences, interpreter: Bool) -> String {
        interpreter
            ? preferences.tr(
                "Có JIT (StikDebug, StosDebug, SideStore, AltStore, TrollStore) QEMU dịch mã máy ảo sang mã máy thật nên nhanh nhất. Không có JIT, Cityiscoding chạy cùng máy ảo bằng trình thông dịch QEMU (TCI): cài đặt và khởi động lâu hơn, lệnh nặng (apk, npm, biên dịch) chậm hơn nhiều lần, nhưng gõ lệnh thường vẫn dùng được. Ổ đĩa giữ nguyên, nên bật JIT sau này chỉ làm máy ảo nhanh hơn. Khi không JIT, bộ công cụ lập trình vẫn tự cài nền ngay khi có mạng nhưng ở mức ưu tiên thấp nhất, nên terminal vẫn gõ được.",
                "With JIT (StikDebug, StosDebug, SideStore, AltStore, TrollStore) QEMU translates guest code to real machine code, the fastest mode. Without JIT, Cityiscoding runs the same VM with QEMU's interpreter (TCI): setup and boot take longer and heavy commands (apk, npm, compilers) are several times slower, but everyday shell use works. The disk stays the same, so enabling JIT later only makes the VM faster. Without JIT, toolchains are not installed in the background (install them from the terminal menu).")
            : preferences.tr(
                "QEMU dịch mã máy ảo bằng JIT. Không có JIT (StikDebug, StosDebug, SideStore, AltStore hoặc TrollStore) máy ảo không chạy được. Bấm Cài đặt sẽ tự yêu cầu JIT nếu cần.",
                "QEMU translates guest code with JIT. Without JIT (StikDebug, StosDebug, SideStore, AltStore or TrollStore) the VM cannot run. Install asks for JIT when needed.")
    }
}
