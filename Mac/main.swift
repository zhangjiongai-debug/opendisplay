import Foundation

// Fork: the same executable doubles as the root keep-awake daemon, started by
// launchd from a root-owned copy with this flag. It must branch off before any
// SwiftUI / AppKit / Sparkle start-up.
if CommandLine.arguments.contains(KeepAwakeConfig.daemonFlag) {
    KeepAwakeDaemon.run()
}

OpenSidecarMacApp.main()
