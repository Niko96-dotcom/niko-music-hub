import Foundation

/// What a file name alone says about its file, each answer worked out once. Role detection and ranking ask for
/// most of them several times per candidate, and the parsing behind them was most of their work. A scan passes one
/// value through both. The rules stay with their owners (`PreviewSongIdentity`, `PreviewFilenameSemantics`,
/// `PreviewProductionMaturity`, `PreviewFilenameParser`).
struct PreviewFilenameFacts {
    let fileName: String
    let identity: PreviewSongIdentity?
    /// The words of the whole name.
    let tokens: Set<String>
    /// The words that can be export labels.
    let roleTokens: Set<String>
    let taggedPartialExportTokens: Set<String>
    let isPartialExport: Bool
    let isTechnicalExport: Bool
    let maturity: PreviewProductionMaturity
    /// `PreviewFilenameParser.parseVersionNumber`.
    let version: Int?
    /// `PreviewFilenameParser.effectiveRankVersion`.
    let rankVersion: Int?

    init(_ fileName: String) {
        self.fileName = fileName
        identity = PreviewSongIdentity.parse(fileName)
        tokens = PreviewFilenameSemantics.tokens(in: fileName)
        roleTokens = PreviewFilenameSemantics.roleTokens(identity: identity, allTokens: tokens)
        taggedPartialExportTokens = PreviewFilenameSemantics.taggedPartialExportTokens(in: fileName)
        isPartialExport = PreviewFilenameSemantics.isPartialExport(roleTokens) || !taggedPartialExportTokens.isEmpty
        isTechnicalExport = PreviewSongIdentity.isTechnicalExport(fileName, identity: identity)
        maturity = PreviewProductionMaturity.detect(from: fileName)
        version = PreviewFilenameParser.parseVersionNumber(from: fileName)
        rankVersion = PreviewFilenameParser.effectiveRankVersion(from: fileName, explicit: version)
    }
}
