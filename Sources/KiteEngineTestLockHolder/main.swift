// A test-only tool that KiteEngineTests launches as a second process. It takes
// the same kind of lock as `RunLock` on the file named by its one argument, writes
// "L" and a newline once it holds it, and keeps it until standard input closes or
// the test kills it. Killing it proves that the system releases the lock when a
// process dies. It isn't a product, so packages that use KiteEngine never build it.
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 2 else { exit(2) }
let descriptor = open(arguments[1], O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else { exit(1) }
FileHandle.standardOutput.write(Data("L\n".utf8))
_ = FileHandle.standardInput.readData(ofLength: 1)
