import Darwin
import Foundation

/// Ends a scenario's process at once when it crashes, with 128 and the signal as its status, instead of after the
/// system's crash report, which can hold it for minutes: the scenario fails either way (`Isolation`).
enum CrashExit {
    static func install() {
        var port = mach_port_t()
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS,
              mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS
        else { return }
        let mask = EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION | EXC_MASK_ARITHMETIC | EXC_MASK_BREAKPOINT
        task_set_exception_ports(mach_task_self_, exception_mask_t(mask), port, EXCEPTION_DEFAULT, THREAD_STATE_NONE)
        let receiver = port
        Thread.detachNewThread {
            // exception_raise's request: the header, a body, the thread and task, an NDR record, then the type.
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1024, alignment: 8)
            let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
            guard mach_msg(header, MACH_RCV_MSG, 0, 1024, receiver, MACH_MSG_TIMEOUT_NONE, mach_port_t(MACH_PORT_NULL)) == KERN_SUCCESS else { return }
            let signal = switch buffer.load(fromByteOffset: 60, as: Int32.self) {
            case EXC_BAD_ACCESS: SIGSEGV
            case EXC_BAD_INSTRUCTION: SIGILL
            case EXC_ARITHMETIC: SIGFPE
            default: SIGTRAP
            }
            _exit(128 + signal)
        }
        // abort(), and Metal's validation failures, which call it.
        signal(SIGABRT) { _exit(128 + $0) }
    }
}
