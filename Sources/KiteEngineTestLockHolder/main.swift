// A test-only tool that KiteEngineTests launches as a second process. It takes
// the engine's own run lock in the store folder named by its one argument, writes
// "L" and a newline once it holds it, and keeps it until standard input closes or
// the test kills it. Killing it proves that the system releases the lock when a
// process dies. It isn't a product, so packages that use KiteEngine never build it.
import Foundation
import KiteEngine

let arguments = CommandLine.arguments
guard arguments.count == 2 else { exit(2) }
guard let lock = try? SharedStore(directory: URL(filePath: arguments[1])).lock() else { exit(1) }
withExtendedLifetime(lock) {
    FileHandle.standardOutput.write(Data("L\n".utf8))
    _ = FileHandle.standardInput.readData(ofLength: 1)
}
