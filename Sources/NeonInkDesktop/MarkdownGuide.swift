/// Embedded in both the standalone helper and server. The site publishes the same file.
package enum MarkdownGuide {
    package static let instructions = "Before writing Markdown, call get_markdown_guide with no arguments for this version’s syntax, examples and rendering limits, including local MP4 embeds."
    package static let text = String(decoding: PackageResources.MarkdownGuide_md, as: UTF8.self)
}
