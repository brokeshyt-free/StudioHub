import Foundation
import StudioContract
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

let args = CommandLine.arguments

func argValue(_ flag: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

guard let leasePath = argValue("--lease", in: args),
      let ownerRaw = argValue("--owner", in: args),
      let owner = WorkerOwner(rawValue: ownerRaw),
      let projectID = argValue("--project", in: args) else {
    fputs("Usage: lease-probe --lease <path> --owner <shakespeare-worker|video-worker> --project <id> [--hold-ms <ms>] [--sleep-forever]\n", stderr)
    exit(2)
}

let holdMs = Int(argValue("--hold-ms", in: args) ?? "10") ?? 10
let sleepForever = args.contains("--sleep-forever")
let manager = LeaseManager(leaseURL: URL(fileURLWithPath: leasePath))

do {
    _ = try manager.acquire(owner: owner, projectID: projectID)
    print("ACQUIRED \(getpid())")
    fflush(stdout)

    if sleepForever {
        while true {
            sleep(60)
        }
    } else {
        usleep(useconds_t(max(0, holdMs)) * 1000)
        try manager.release(owner: owner)
        print("RELEASED \(getpid())")
        fflush(stdout)
    }
} catch LeaseError.busy(let existing) {
    print("BUSY \(existing.owner.rawValue) \(existing.pid)")
    fflush(stdout)
    exit(1)
} catch {
    fputs("ERROR \(error)\n", stderr)
    exit(3)
}
