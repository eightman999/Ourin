import AppKit
import SwiftUI

if let name = CommandLine.arguments.dropFirst().first, let command = OurinToolCommand(rawValue: name) {
    exit(command.run(arguments: Array(CommandLine.arguments.dropFirst(2))))
} else {
    OurinApp.main()
}
