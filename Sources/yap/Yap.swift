import ArgumentParser

// MARK: - yap

@main struct Yap: AsyncParsableCommand {
    /// The release this is, or follows. `yap --version` and the MCP server report it; the Release
    /// workflow refuses a tag that doesn't match it.
    static let version = "1.2.1"

    static let configuration = CommandConfiguration(
        abstract: "A CLI for on-device speech transcription.",
        version: version,
        subcommands: [
            Transcribe.self,
            Listen.self,
            Dictate.self,
            ListenAndDictate.self,
            Web.self,
            MCP_Command.self,
            ReadingCheck.self,
        ],
        defaultSubcommand: Transcribe.self
    )
}
