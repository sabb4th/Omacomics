import UniformTypeIdentifiers

extension UTType {
    static let cbz = UTType(exportedAs: "com.sabb4th.omacomics.cbz")
    static let cbr = UTType(exportedAs: "com.sabb4th.omacomics.cbr")
    static let cbt = UTType(exportedAs: "com.sabb4th.omacomics.cbt")
    static let cb7 = UTType(exportedAs: "com.sabb4th.omacomics.cb7")
    /// Every file type the library can import, for the file pickers.
    static let comicFiles: [UTType] = [.cbz, .cbr, .cbt, .cb7, .pdf, .epub, UTType("public.tar-archive"), .zip,
                                       UTType("com.rarlab.rar-archive"), UTType("org.7-zip.7-zip-archive"),
                                       UTType(filenameExtension: "gz"), UTType(filenameExtension: "tgz")].compactMap { $0 }
}
