import Foundation

@main
enum WinInMacMain {
    static func main() {
        if CLICommandRouter.shouldRunCLI(
            arguments: CommandLine.arguments,
            environment: ProcessInfo.processInfo.environment
        ) {
            let code = WinInMacCLI.run(arguments: CommandLine.arguments)
            Foundation.exit(code)
        } else {
            WinInMacApp.main()
        }
    }
}
