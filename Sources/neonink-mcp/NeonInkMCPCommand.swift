import Darwin
import Foundation
import NeonInkCore

@main
struct NeonInkMCPCommand {
    static func main() async {
        let action: MCPServerCLIAction
        do {
            action = try MCPServerCLIOptions.parse(CommandLine.arguments)
        } catch let error as MCPServerCLIError {
            writeStderr("error: \(error.message)\n")
            Darwin.exit(2)
        } catch {
            writeStderr("error: failed to parse command-line arguments.\n")
            Darwin.exit(2)
        }

        switch action {
        case .printHelp:
            print(MCPServerCLIOptions.helpText)
            return

        case .printVersion:
            print("\(MCPServerInfo.defaultName) \(MCPServerInfo.defaultVersion)")
            return

        case .run(let overrideStateURL):
            let channels: MCPStdioChannels
            do {
                channels = try MCPStdioIsolation.isolateProcessStdio()
            } catch {
                writeStderr("error: failed to isolate stdio descriptors.\n")
                Darwin.exit(1)
            }
            defer { channels.closeOwnedDescriptors() }

            let logger = MCPDiagnosticLogger(fileDescriptor: channels.diagnosticFD)
            let stateURL = overrideStateURL ?? PersistenceStore().fileURL
            let configuration = MCPServerConfiguration()
            let handler = MCPLiveToolHandler(
                stateURL: stateURL,
                limits: configuration.limits
            )
            let server = MCPServer(
                handler: handler,
                configuration: configuration,
                logger: logger
            )
            let runner = MCPStdioServerRunner(
                server: server,
                channels: channels,
                maxMessageBytes: configuration.limits.maxMessageBytes,
                logger: logger
            )

            do {
                try await runner.run()
            } catch {
                logger.log("Transport terminated with error: \(String(describing: error))")
                Darwin.exit(1)
            }
        }
    }

    private static func writeStderr(_ message: String) {
        _ = try? MCPFramedLineWriter.writeAll(Data(message.utf8), to: STDERR_FILENO)
    }
}
